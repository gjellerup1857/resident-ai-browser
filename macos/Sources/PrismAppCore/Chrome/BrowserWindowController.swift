import AppKit
import CefBridge
import Combine
import PrismCoreService
import PrismSecurity
import SwiftUI
import UniformTypeIdentifiers

@MainActor
public protocol BrowserWindowControllerDelegate: AnyObject {
    func browserWindowControllerDidRequestNewWindow(_ controller: BrowserWindowController)
    func browserWindowControllerDidRequestNewIncognitoWindow(_ controller: BrowserWindowController)
    func browserWindowController(_ controller: BrowserWindowController, didRequestSettingsTab tab: SettingsTab?)
    func browserWindowControllerWillClose(_ controller: BrowserWindowController)
    func browserWindowController(
        _ controller: BrowserWindowController,
        didRequestMoveTabToNewWindow url: String,
        title: String,
        isAudioMuted: Bool
    ) -> BrowserWindowController?
    func browserWindowController(
        _ controller: BrowserWindowController,
        didRequestOpenURLInProfileContainer url: String,
        profile: BrowserProfile
    ) -> BrowserWindowController?
}

public extension BrowserWindowControllerDelegate {
    func browserWindowControllerDidRequestNewIncognitoWindow(_ controller: BrowserWindowController) {}
    func browserWindowController(
        _ controller: BrowserWindowController,
        didRequestMoveTabToNewWindow url: String,
        title: String,
        isAudioMuted: Bool
    ) -> BrowserWindowController? {
        browserWindowControllerDidRequestNewWindow(controller)
        return nil
    }
    func browserWindowController(
        _ controller: BrowserWindowController,
        didRequestOpenURLInProfileContainer url: String,
        profile: BrowserProfile
    ) -> BrowserWindowController? {
        browserWindowControllerDidRequestNewWindow(controller)
        return nil
    }
}

/// Strong action carrier stored in `NSMenuItem.representedObject` for native tab context menus.
@MainActor
private final class TabContextMenuActionBox: NSObject {
    let performAction: @MainActor () -> Void

    init(_ performAction: @escaping @MainActor () -> Void) {
        self.performAction = performAction
    }
}

/// Non-isolated observer container guaranteeing `NotificationCenter` tokens are always removed
/// even if a `BrowserWindowController` is deallocated without an explicit `performCleanupOnClose()`.
private final class WindowNotificationObserverBox: @unchecked Sendable {
    private let lock = NSLock()
    private let center: NotificationCenter
    private var tokens: [NSObjectProtocol] = []

    init(center: NotificationCenter) {
        self.center = center
    }

    func add(_ token: NSObjectProtocol) {
        lock.lock()
        tokens.append(token)
        lock.unlock()
    }

    func removeAll() {
        lock.lock()
        let current = tokens
        tokens.removeAll()
        lock.unlock()
        for token in current {
            center.removeObserver(token)
        }
    }

    deinit {
        removeAll()
    }
}

/// Scoped per-`PrismCoreService` registry so secondary windows opened via `Cmd+N` (`WindowManager`)
/// automatically inherit the owning app's unforgeable `RedActionConfirmationPresenting` handler
/// without introducing cross-test global state pollution.
private final class CoreServiceRedActionPresenterRegistry: @unchecked Sendable {
    static let shared = CoreServiceRedActionPresenterRegistry()

    private struct Entry {
        weak var coreService: PrismCoreService?
        var presenter: any RedActionConfirmationPresenting
    }

    private let lock = NSLock()
    private var entries: [ObjectIdentifier: Entry] = [:]

    func register(
        _ presenter: (any RedActionConfirmationPresenting)?,
        for coreService: PrismCoreService
    ) {
        let key = ObjectIdentifier(coreService)
        lock.lock()
        defer { lock.unlock() }
        pruneDeadLocked()
        if let presenter {
            entries[key] = Entry(coreService: coreService, presenter: presenter)
        } else {
            entries.removeValue(forKey: key)
        }
    }

    func presenter(for coreService: PrismCoreService) -> (any RedActionConfirmationPresenting)? {
        let key = ObjectIdentifier(coreService)
        lock.lock()
        defer { lock.unlock() }
        guard let entry = entries[key], entry.coreService != nil else {
            entries.removeValue(forKey: key)
            return nil
        }
        return entry.presenter
    }

    private func pruneDeadLocked() {
        entries = entries.filter { $0.value.coreService != nil }
    }
}

/// Non-expanding `NSHostingView` subclass preventing embedded SwiftUI internal pages
/// (New Tab, Settings, History, Bookmarks, Downloads) from propagating intrinsic/minimum size
/// constraints upward and unexpectedly expanding the owning `NSWindow` off-screen.
@MainActor
private final class WindowSafeHostingView<Content: View>: NSHostingView<Content> {
    required init(rootView: Content) {
        super.init(rootView: rootView)
        if #available(macOS 13.0, *) {
            self.sizingOptions = []
        }
        wantsLayer = true
        layer?.masksToBounds = true
        setContentHuggingPriority(.init(1), for: .horizontal)
        setContentHuggingPriority(.init(1), for: .vertical)
        setContentCompressionResistancePriority(.init(1), for: .horizontal)
        setContentCompressionResistancePriority(.init(1), for: .vertical)
    }

    @available(*, unavailable)
    @MainActor @objc required dynamic init?(coder aDecoder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: NSView.noIntrinsicMetric)
    }
}

/// Native `NSWindow` subclass ensuring browser-standard keyboard shortcuts (`⌃Tab`, `⌃⇧Tab`,
/// `⌘=`/`⌘+`, `⌘-`, `⌘0`, `⌘⇧T`, `⌘⇧B`, `⌘F`, and `Esc`) dispatch reliably even when focus
/// sits inside an embedded CEF NSView or text field.
@MainActor
private final class PrismBrowserWindow: NSWindow {
    var onBrowserKeyEquivalent: ((NSEvent) -> Bool)?

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if let handler = onBrowserKeyEquivalent, handler(event) {
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}

/// Pure native Swift 6 + AppKit Brave-style browser window:
/// - Layer 1 (Top, inline with macOS traffic lights): `TabStripView` (78pt leading gutter, favicons, drag-reorder, middle-click close, dynamic width compression)
/// - Layer 2 (Directly below tabs, 10pt leading): `UnifiedToolbarView` (navigation, capsule Omnibox + embedded Shields, `GUARD RELAXED`, Side Panel toggle, `☰` native menu)
/// - Layer 3 (Toggleable via `⌘⇧B`): `BookmarksBarView` backed by `BookmarkHistoryStore`
/// - Content Area: `WebContentContainerView` + 44px Native Side Panel Rail + pass-through `LiveActionOverlayView` + floating `FindBarView` (`⌘F`)
@MainActor
public final class BrowserWindowController: NSWindowController,
    NSWindowDelegate,
    TabManagerDelegate,
    TabStripViewDelegate,
    UnifiedToolbarViewDelegate,
    BookmarksBarViewDelegate,
    FindBarViewDelegate,
    BrowserMenuActions
{
    private static let bookmarksBarVisibleDefaultsKey = "com.projectprism.browser.bookmarksBarVisible"
    private static let bookmarksBarDisplayModeDefaultsKey = "com.projectprism.browser.bookmarksBarDisplayMode"
    private static let showTabSearchButtonDefaultsKey = "com.projectprism.browser.showTabSearchButton"
    private static let showHomeButtonDefaultsKey = "com.projectprism.browser.showHomeButton"
    private static let showShieldsBlockedCountDefaultsKey = "com.projectprism.browser.showShieldsBlockedCount"

    public let windowID = UUID()
    public let isIncognito: Bool
    public let coreService: PrismCoreService
    public let tabManager: TabManager
    public let sidePanelController: SidePanelController
    public private(set) var bookmarkHistoryStore: BookmarkHistoryStore
    public let downloadManager: DownloadManager
    public let profileManager: BrowserProfileManager
    public let extensionManager: ChromeExtensionManager
    public let overflowMenuController = BraveOverflowMenuPopoverController()
    public let extensionPopoverController: ChromeExtensionToolbarPopoverController
    public let extensionPopupController: ChromeExtensionPopupPanelController
    public let profilePopoverController = ProfileSwitcherPopoverController()
    public let workflowRecorderPopoverController = WorkflowRecorderPopoverController()
    public let multiAiRelayEngine = MultiAiRelayEngine()
    public let multiAiRelayPopoverController = MultiAiRelayPopoverController()
    public let sidePanelMcpBridge = SidePanelWebLlmMcpBridge()
    public let sidePanelMcpBridgePopoverController = SidePanelMcpBridgePopoverController()
    public let pageContextMenuController = BravePageContextMenuController()
    public let pageQRCodePopoverController: PageQRCodePopoverController
    public let devToolsPanelController: DevToolsPanelController
    public let typographyAndZoomApplier: TypographyAndZoomApplier
    public let startupAndChromeApplier: StartupAndChromeApplier
    public let contentAndPermissionsApplier: ContentAndPermissionsApplier
    public let shieldsPolicyApplier: ShieldsPolicyApplier
    public let privacyAndClearDataApplier: PrivacyAndClearDataApplier
    public let searchAndOmniboxApplier: SearchAndOmniboxApplier
    public let languageDownloadAutofillApplier: LanguageDownloadAutofillApplier
    public let accessibilityAndSystemApplier: AccessibilityAndSystemApplier
    public let liveActionOverlayView = LiveActionOverlayView()
    public let dualTargetCdpBridge: DualTargetCdpBridge
    public let cefLiveDebugBridge: CefLiveDebugBridge
    public let aiReaderController: AiReaderResearchController
    public let intelligenceCoordinator: IntelligenceWorkspaceCoordinator
    public let actionRecorderEngine: ActionRecorderEngine
    public let browsingMemoryStore: LocalBrowsingMemoryStore
    public let liveActionCoordinator: LiveActionAgentCoordinator
    public weak var delegate: BrowserWindowControllerDelegate?

    /// Related or conflicting local browsing memories surfaced at the top of the Ora AI sidebar.
    public private(set) var activeMemoryHints: [LocalMemoryRelationHint] = []

    /// Currently active user profile displayed on this window's toolbar avatar and backing its bookmarks.
    public private(set) var activeProfile: BrowserProfile
    /// Current target destination opened when clicking the optional toolbar Home button.
    public private(set) var homeButtonDestination: HomeButtonDestination = .newTab
    /// Custom URL used when `homeButtonDestination == .customURL`.
    public private(set) var homeButtonCustomURL: String = ""
    /// Default webpage zoom percentage (`25...500`) synchronized from Settings -> Appearance / Accessibility.
    public private(set) var defaultPageZoomPercent: Int = BrowserPreferencesStore.defaultPageZoomPercent
    /// Default webpage font size (pt) synchronized from Settings -> Appearance.
    public private(set) var defaultFontSizePt: Int = BrowserPreferencesStore.defaultFontSizePt
    /// Minimum webpage font size (pt) synchronized from Settings -> Accessibility.
    public private(set) var minimumFontSizePt: Int = BrowserPreferencesStore.defaultMinimumFontSizePt
    /// Current horizontal docking edge (`.right` or `.left`) synchronized from Settings -> Appearance.
    public private(set) var sidePanelPosition: SidePanelPosition = .right
    /// Active Ora AI sidebar hosting view lazily mounted into `sidePanelController.setCustomPanelView(_:)`.
    public private(set) var oraAISidebarView: OraAISidebarHostingView?
    /// Active Multi-AI Tab Relay sidebar hosting view lazily mounted into `sidePanelController.setRelayPanelView(_:)`.
    public private(set) var multiAiRelaySidebarView: MultiAiRelayHostingView?

    public let tabStripView = TabStripView()
    public let verticalTabSidebarView = VerticalTabSidebarView()
    public let toolbarView = UnifiedToolbarView()
    public let bookmarksBarView = BookmarksBarView()
    public let webContentContainer = WebContentContainerView()
    public let findBarView = FindBarView()
    /// Whether this browser window currently renders tabs in the Brave-style Vertical Tabs sidebar.
    public private(set) var useVerticalTabs: Bool = false
    /// Reading List folder path inside `BookmarkHistoryStore`.
    public static let readingListFolderPath: [String] = ["閱讀清單"]

    /// Most recent main-tab citation highlight event applied via `[來源 N]` click navigation.
    public private(set) var lastMainTabHighlightEvent: SourceHighlightEvent?
    /// Optional provider supplying extracted reader Markdown in bridge-host-only environments.
    public var readerMarkdownFallbackProvider: (@MainActor (String) -> String?)?
    /// Ordered history of `PrismCefHostHandle` pointer addresses detached via `dualTargetCdpBridge.detachHost`
    /// prior to host destruction (hibernation, tab close, or window teardown).
    public private(set) var detachedCefHostAddresses: [UInt] = []
    /// Optional hook invoked immediately after detaching a `PrismCefHostHandle` prior to teardown.
    public var onDidDetachCefHost: ((OpaquePointer, UUID) -> Void)?
    /// Sparkle 2 update controller used by the application menu's "檢查更新…" action.
    public let updateController: SparkleUpdateController
    /// Current Brave-style Bookmarks Bar display mode (`.always`, `.newTabOnly`, or `.never`).
    public private(set) var bookmarksBarDisplayMode: BookmarksBarDisplayMode = .newTabOnly

    private let rootVisualEffect = NSVisualEffectView()
    private var tabStripHeightConstraint: NSLayoutConstraint?
    private let notificationCenter: NotificationCenter
    private let observerBox: WindowNotificationObserverBox
    private let systemObserverBox = WindowNotificationObserverBox(center: .default)
    private let preferencesStore: UserDefaults?
    private let keychainStore: PrismKeychainStore
    private let authGate: LocalAuthGate
    public let oraAIConfigStore: OraAIConfigStore
    private var _settingsViewModel: SettingsViewModel?
    private var settingsHostingView: NSHostingView<SettingsView>?
    private var newTabHostingView: NSHostingView<BraveNewTabView>?
    private var historyHostingView: NSHostingView<BraveHistoryPageView>?
    private var bookmarksHostingView: NSHostingView<BraveBookmarksPageView>?
    private var downloadsHostingView: NSHostingView<BraveDownloadsPageView>?
    private var viewSourceHostingView: NSHostingView<ViewSourcePageView>?
    private var devToolsOwnerTabID: UUID?
    private var lastSettingsInjectedByTabID: [UUID: (url: String, loadEndCount: Int)] = [:]
    private var downloadsCancellable: AnyCancellable?
    private var remoteMcpTunnelCancellable: AnyCancellable?
    private var localMcpStatusCancellable: AnyCancellable?
    private var tabSearchPopover: NSPopover?
    private var dualTargetHostProvider: ClosureDualTargetHostProvider?
    private var shieldsPopover: NSPopover?
    private var shieldsPopoverViewModel: ShieldsPopoverViewModel?
    /// Pure native borderless floating card controller for the toolbar AI Toolbox (`wand.and.stars`).
    public let aiToolboxPanelController = AiToolboxFloatingPanelController()
    private var redActionPresenter: (any RedActionConfirmationPresenting)?

    /// Exposed read-only accessor for verifying AI Toolbox floating panel geometry and appearance in tests.
    public var activeAiToolboxPanel: AiToolboxFloatingPanel? {
        aiToolboxPanelController.panel
    }
    private var lastSidePanelEffectiveWidth: CGFloat = 0
    private var sessionHistoryEntries: [ImportedHistoryEntry] = []
    private var lastPersistedVisitByTabID: [UUID: (url: String, loadEndCount: Int)] = [:]
    private var lastIndexedMemoryByTabID: [UUID: (url: String, loadEndCount: Int)] = [:]
    private var lastInjectedExtensionByTabID: [UUID: (url: String, loadEndCount: Int)] = [:]
    private var lastSyncedFaviconByTabID: [UUID: (url: String, faviconURL: String)] = [:]
    private var lastSessionHistoryKeyByTabID: [UUID: (url: String, title: String)] = [:]
    private var lastMemoryHintsKey: (tabID: UUID, url: String, loadEndCount: Int)?
    private var memoryHintsTask: Task<Void, Never>?
    private var omniboxSuggestionsTask: Task<Void, Never>?
    private var omniboxQueryGeneration: UInt64 = 0
    private var lastNewTabBlockedCountRendered: Int = -1
    private var observedDebugHostAddresses: Set<UInt> = []
    private var recorderNodeIDByTabAndSelector: [UUID: [String: UInt32]] = [:]
    private var nextRecorderNodeIDByTab: [UUID: UInt32] = [:]
    private var lastRecordedPageURLByTab: [UUID: String] = [:]
    private let oraAIMemoryBannerModel = OraAIMemoryBannerModel()
    private var newTabUseAuroraBackground: Bool = true
    private var newTabShowStatsCard: Bool = true
    private var newTabShowQuickAccessCard: Bool = true
    public private(set) var showAllBookmarksButton: Bool = true
    private var frameBeforeScreenZoom: NSRect?
    private var hasCleanedUpOnClose = false

    /// Inspectable list of currently allocated internal-page `NSHostingView` instances (for layout safety tests).
    public var allocatedInternalPageHostingViews: [NSView] {
        [
            settingsHostingView,
            newTabHostingView,
            historyHostingView,
            bookmarksHostingView,
            downloadsHostingView,
            viewSourceHostingView,
        ].compactMap { $0 }
    }

    /// Shared or lazily constructed `SettingsViewModel` backing in-tab `prism://settings/*` pages.
    public var settingsViewModel: SettingsViewModel {
        if let existing = _settingsViewModel {
            return existing
        }
        let created = SettingsViewModel(
            coreService: coreService,
            keychainStore: keychainStore,
            authGate: authGate,
            preferencesStore: preferencesStore,
            notificationCenter: notificationCenter,
            oraAIConfigStore: oraAIConfigStore
        )
        bindSettingsViewModelCallbacks(created)
        _settingsViewModel = created
        return created
    }

    /// Registers a `RedActionConfirmationPresenting` handler scoped specifically to `coreService`
    /// so every window opened for that service (including `Cmd+N` secondary windows) inherits it.
    public static func registerRedActionPresenter(
        _ presenter: (any RedActionConfirmationPresenting)?,
        for coreService: PrismCoreService
    ) {
        CoreServiceRedActionPresenterRegistry.shared.register(presenter, for: coreService)
    }

    /// Returns the registered `RedActionConfirmationPresenting` handler for `coreService`, if any.
    public static func registeredRedActionPresenter(
        for coreService: PrismCoreService
    ) -> (any RedActionConfirmationPresenting)? {
        CoreServiceRedActionPresenterRegistry.shared.presenter(for: coreService)
    }

    public var isGuardRelaxedBadgeVisible: Bool {
        toolbarView.isGuardRelaxedBadgeVisible
    }

    public var isBookmarksBarVisible: Bool {
        bookmarksBarView.isBarVisible
    }

    public var isFindBarVisible: Bool {
        findBarView.isFindBarVisible
    }

    public init(
        coreService: PrismCoreService,
        initialURL: String = AddressBarInputResolver.defaultHomeURL,
        notificationCenter: NotificationCenter = .default,
        hibernationCoordinator: TabHibernationCoordinator? = nil,
        redActionPresenter: (any RedActionConfirmationPresenting)? = nil,
        preferencesStore: UserDefaults? = .standard,
        bookmarkHistoryStore: BookmarkHistoryStore? = nil,
        keychainStore: PrismKeychainStore = .system(),
        authGate: LocalAuthGate = .live,
        settingsViewModel: SettingsViewModel? = nil,
        isIncognito: Bool = false,
        downloadManager: DownloadManager = .shared,
        profileManager: BrowserProfileManager = .shared,
        extensionManager: ChromeExtensionManager = .shared,
        browsingMemoryStore: LocalBrowsingMemoryStore? = nil
    ) {
        self.isIncognito = isIncognito
        self.coreService = coreService
        self.notificationCenter = notificationCenter
        self.observerBox = WindowNotificationObserverBox(center: notificationCenter)
        self.keychainStore = keychainStore
        self.authGate = authGate
        self._settingsViewModel = settingsViewModel
        self.downloadManager = downloadManager
        self.profileManager = profileManager
        self.extensionManager = extensionManager
        self.extensionPopoverController = ChromeExtensionToolbarPopoverController(
            manager: extensionManager,
            notificationCenter: notificationCenter
        )
        self.extensionPopupController = ChromeExtensionPopupPanelController(
            manager: extensionManager,
            notificationCenter: notificationCenter
        )
        self.pageQRCodePopoverController = PageQRCodePopoverController(
            notificationCenter: notificationCenter
        )
        self.devToolsPanelController = DevToolsPanelController(hostBridge: .noop)
        self.activeProfile = profileManager.activeProfile

        // Respect explicit `nil` and custom test suites; avoid polluting `.standard` for ephemeral `:memory:` cores.
        let effectivePrefs: UserDefaults?
        if let preferencesStore {
            if preferencesStore === UserDefaults.standard
                && (coreService.dataDirectoryPath == ":memory:" || coreService.dataDirectoryPath.isEmpty)
            {
                effectivePrefs = nil
            } else {
                effectivePrefs = preferencesStore
            }
        } else {
            effectivePrefs = nil
        }
        self.preferencesStore = effectivePrefs
        if let injectedVM = settingsViewModel {
            self.oraAIConfigStore = injectedVM.oraAIConfigStore
        } else if effectivePrefs === UserDefaults.standard
                    && coreService.dataDirectoryPath != ":memory:"
                    && !coreService.dataDirectoryPath.isEmpty
        {
            self.oraAIConfigStore = OraAIConfigStore.shared
        } else {
            self.oraAIConfigStore = OraAIConfigStore(
                keychainStore: keychainStore,
                userDefaults: effectivePrefs
            )
        }
        let browserPrefs = BrowserPreferencesStore(userDefaults: effectivePrefs)

        let windowTypographyScale: BrowserInterfaceTypographyScale = (effectivePrefs === UserDefaults.standard)
            ? .shared
            : BrowserInterfaceTypographyScale(
                preferencesStore: browserPrefs,
                notificationCenter: notificationCenter
            )
        self.typographyAndZoomApplier = TypographyAndZoomApplier(
            preferencesStore: browserPrefs,
            notificationCenter: notificationCenter,
            typographyScale: windowTypographyScale
        )
        self.startupAndChromeApplier = StartupAndChromeApplier(
            preferencesStore: effectivePrefs,
            notificationCenter: notificationCenter
        )
        self.contentAndPermissionsApplier = ContentAndPermissionsApplier(
            coreService: coreService,
            preferencesStore: browserPrefs,
            notificationCenter: notificationCenter
        )
        self.shieldsPolicyApplier = ShieldsPolicyApplier(
            preferencesStore: browserPrefs,
            notificationCenter: notificationCenter
        )
        self.privacyAndClearDataApplier = PrivacyAndClearDataApplier(
            preferencesStore: browserPrefs,
            notificationCenter: notificationCenter
        )
        self.searchAndOmniboxApplier = SearchAndOmniboxApplier(
            preferencesStore: effectivePrefs,
            notificationCenter: notificationCenter,
            zeroAiConfigPath: coreService.zeroAiConfigPath,
            securityPolicyProvider: { [coreService] in coreService.getSecurityPolicy() }
        )
        self.languageDownloadAutofillApplier = LanguageDownloadAutofillApplier(
            preferencesStore: browserPrefs,
            localization: .shared,
            downloadManager: downloadManager,
            notificationCenter: notificationCenter,
            installedExtensionsProvider: { [extensionManager] in extensionManager.extensions },
            applyImmediately: false
        )
        self.accessibilityAndSystemApplier = AccessibilityAndSystemApplier(
            preferencesStore: browserPrefs,
            notificationCenter: notificationCenter
        )

        self.bookmarkHistoryStore = bookmarkHistoryStore
            ?? (isIncognito
                ? BookmarkHistoryStore(storageURL: nil)
                : BookmarkHistoryStore(dataDirectoryPath: coreService.dataDirectoryPath))

        let resolvedExtendedEngine = isIncognito
            ? browserPrefs.loadPrivateExtendedSearchEngine()
            : browserPrefs.loadDefaultExtendedSearchEngine()
        let resolvedSearchEngine = resolvedExtendedEngine.legacyPreference ?? .google
        let tabs = TabManager(
            windowID: windowID,
            coreService: coreService,
            hibernationCoordinator: hibernationCoordinator,
            defaultSearchEngine: resolvedSearchEngine,
            isIncognito: isIncognito,
            defaultExtendedSearchEngine: resolvedExtendedEngine
        )
        self.tabManager = tabs

        // Keep initial side-panel layout `.disabled` so cold start allocates zero extra CEF hosts
        // until the user opens the 44px rail or toggles it on from Settings.
        let sidePanel = SidePanelController(
            coreService: coreService,
            isFeatureEnabled: true,
            initialLayoutMode: .disabled,
            initialAiReadEnabled: true,
            notificationCenter: notificationCenter
        )
        self.sidePanelController = sidePanel

        let effectiveRedActionPresenter = redActionPresenter
            ?? CoreServiceRedActionPresenterRegistry.shared.presenter(for: coreService)
        self.redActionPresenter = effectiveRedActionPresenter
        let cdpBridge = DualTargetCdpBridge(
            coreService: coreService,
            hostProvider: nil,
            redActionPresenter: effectiveRedActionPresenter
        )
        self.dualTargetCdpBridge = cdpBridge
        let debugBridge = CefLiveDebugBridge(coreService: coreService)
        self.cefLiveDebugBridge = debugBridge
        let readerCtrl = AiReaderResearchController(bridge: cdpBridge)
        self.aiReaderController = readerCtrl
        let intelConfigStore: OraAIConfigStore
        if effectivePrefs == nil && (coreService.dataDirectoryPath == ":memory:" || coreService.dataDirectoryPath.isEmpty) {
            intelConfigStore = OraAIConfigStore(keychainStore: keychainStore, userDefaults: nil)
        } else {
            intelConfigStore = .shared
        }
        self.intelligenceCoordinator = IntelligenceWorkspaceCoordinator(
            bridge: cdpBridge,
            researchController: readerCtrl,
            configStore: intelConfigStore
        )
        self.actionRecorderEngine = ActionRecorderEngine()
        if let explicitMemoryStore = browsingMemoryStore {
            self.browsingMemoryStore = explicitMemoryStore
        } else if isIncognito || coreService.dataDirectoryPath == ":memory:" || coreService.dataDirectoryPath.isEmpty {
            self.browsingMemoryStore = LocalBrowsingMemoryStore(
                storageURL: nil,
                zeroAiConfigPath: coreService.zeroAiConfigPath,
                securityPolicyProvider: { [coreService] in coreService.getSecurityPolicy() },
                notificationCenter: notificationCenter
            )
        } else {
            self.browsingMemoryStore = LocalBrowsingMemoryStore.shared
        }
        self.liveActionCoordinator = LiveActionAgentCoordinator(
            coreService: coreService,
            cdpBridge: cdpBridge,
            overlayView: liveActionOverlayView
        )
        self.updateController = SparkleUpdateController()

        let window = PrismBrowserWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1280, height: 840),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = isIncognito ? "Project Prism（無痕）" : "Project Prism"
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.toolbarStyle = .unified
        window.isOpaque = true
        window.backgroundColor = NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            return isDark
                ? NSColor(srgbRed: 0x1B / 255.0, green: 0x1C / 255.0, blue: 0x20 / 255.0, alpha: 1.0)
                : NSColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 1.0)
        }
        window.minSize = NSSize(width: 720, height: 480)
        window.isReleasedWhenClosed = false
        window.center()

        super.init(window: window)

        window.delegate = self
        window.onBrowserKeyEquivalent = { [weak self] event in
            self?.handleBrowserShortcutEvent(event) ?? false
        }

        tabManager.delegate = self
        tabStripView.delegate = self
        verticalTabSidebarView.delegate = self
        verticalTabSidebarView.pairedHorizontalStripView = tabStripView
        verticalTabSidebarView.onRequestDisableVerticalTabs = { [weak self] in
            self?.setUseVerticalTabs(false, persistAndBroadcast: true)
        }
        toolbarView.delegate = self
        bookmarksBarView.delegate = self
        findBarView.delegate = self

        setupWindowContent(in: window)
        configureToolbarContextMenuCallbacks()
        configureBookmarksBarCallbacks()
        configureSprint3Integrations()
        configureBlueprintIntegrations()
        configureWebContainerCallbacks()
        subscribeToBroadcastNotifications()
        subscribeToDownloadUpdates()
        subscribeToRemoteMcpTunnelUpdates()
        if let existingSettingsVM = _settingsViewModel {
            bindSettingsViewModelCallbacks(existingSettingsVM)
        }
        refreshGuardRelaxedBadge(animated: false)

        // Restore persisted Brave appearance & content preferences before creating the initial tab.
        if let rawMode = effectivePrefs?.string(forKey: Self.bookmarksBarDisplayModeDefaultsKey),
           let parsedMode = BookmarksBarDisplayMode(rawValue: rawMode)
        {
            bookmarksBarDisplayMode = parsedMode
        } else if effectivePrefs?.bool(forKey: Self.bookmarksBarVisibleDefaultsKey) == true {
            bookmarksBarDisplayMode = .always
        } else {
            bookmarksBarDisplayMode = .newTabOnly
        }

        if let store = effectivePrefs, store.object(forKey: Self.showTabSearchButtonDefaultsKey) != nil {
            tabStripView.isTabSearchButtonVisible = store.bool(forKey: Self.showTabSearchButtonDefaultsKey)
        } else {
            tabStripView.isTabSearchButtonVisible = true
        }

        if let store = effectivePrefs, store.object(forKey: Self.showHomeButtonDefaultsKey) != nil {
            toolbarView.setHomeButtonVisible(store.bool(forKey: Self.showHomeButtonDefaultsKey))
        } else {
            toolbarView.setHomeButtonVisible(false)
        }

        if let store = effectivePrefs, store.object(forKey: Self.showShieldsBlockedCountDefaultsKey) != nil {
            toolbarView.setShieldsBadgeCountVisible(store.bool(forKey: Self.showShieldsBlockedCountDefaultsKey))
        } else {
            toolbarView.setShieldsBadgeCountVisible(true)
        }

        toolbarView.setAiToolboxButtonVisible(browserPrefs.loadShowAiToolboxButton())
        toolbarView.setWorkflowRecorderButtonVisible(browserPrefs.loadShowWorkflowRecorderButton())
        setUseVerticalTabs(browserPrefs.loadUseVerticalTabs(), persistAndBroadcast: false)

        newTabUseAuroraBackground = browserPrefs.loadBool(
            forKey: BrowserPreferencesStore.Keys.newTabUseAuroraBackground,
            default: true
        )
        newTabShowStatsCard = browserPrefs.loadBool(
            forKey: BrowserPreferencesStore.Keys.newTabShowStatsCard,
            default: true
        )
        newTabShowQuickAccessCard = browserPrefs.loadBool(
            forKey: BrowserPreferencesStore.Keys.newTabShowQuickAccessCard,
            default: true
        )
        homeButtonDestination = browserPrefs.loadHomeButtonDestination()
        homeButtonCustomURL = browserPrefs.loadString(
            forKey: BrowserPreferencesStore.Keys.homeButtonCustomURL,
            default: ""
        )
        showAllBookmarksButton = browserPrefs.loadShowAllBookmarksButton()
        bookmarksBarView.setAllBookmarksButtonVisible(showAllBookmarksButton)
        defaultPageZoomPercent = browserPrefs.loadDefaultPageZoomPercent()
        defaultFontSizePt = browserPrefs.loadDefaultFontSizePt()
        minimumFontSizePt = browserPrefs.loadMinimumFontSizePt()
        applyFontSizes(defaultFontSizePt: defaultFontSizePt, minimumFontSizePt: minimumFontSizePt)
        applySidePanelPosition(browserPrefs.loadSidePanelPosition())

        if isIncognito {
            toolbarView.setIncognitoMode(true)
        } else {
            toolbarView.setIncognitoMode(false)
            toolbarView.updateProfileDisplay(
                name: activeProfile.name,
                initial: activeProfile.badgeInitial,
                accentColorHex: activeProfile.avatarColorHex,
                isGuest: activeProfile.isGuest
            )
            if effectivePrefs != nil {
                let savedTheme = browserPrefs.loadThemeMode()
                window.appearance = savedTheme.nsAppearance
                let savedDownloadDir = browserPrefs.loadDownloadDirectoryPath()
                if self.downloadManager.downloadDirectoryPath != savedDownloadDir {
                    self.downloadManager.downloadDirectoryPath = savedDownloadDir
                }
                let savedAsk = browserPrefs.loadBool(
                    forKey: BrowserPreferencesStore.Keys.askWhereToSaveBeforeDownload,
                    default: false
                )
                if self.downloadManager.askWhereToSaveBeforeDownload != savedAsk {
                    self.downloadManager.askWhereToSaveBeforeDownload = savedAsk
                }
            }
        }

        bookmarksBarView.refresh(from: self.bookmarkHistoryStore)
        toolbarView.updatePinnedExtensions(self.extensionManager.pinnedExtensions)
        configureExtensionPopupControllerCallbacks()
        configureAllSettingsAppliers(
            hibernationCoordinator: hibernationCoordinator,
            applyInitialPreferences: effectivePrefs != nil
        )
        configureDevToolsAndDeviceEmulation()
        SuppressedChromeWindowRouter.shared.register(self)
        tabManager.createTab(url: initialURL, select: true)
        applyEffectiveBookmarksBarVisibility(animated: false)
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil
            && NSClassFromString("XCTestCase") == nil
        {
            searchAndOmniboxApplier.prewarmIndexInBackground(
                store: self.bookmarkHistoryStore,
                isIncognito: isIncognito
            )
        }
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    private func setupWindowContent(in window: NSWindow) {
        rootVisualEffect.material = .sidebar
        rootVisualEffect.blendingMode = .behindWindow
        rootVisualEffect.state = .followsWindowActiveState
        rootVisualEffect.translatesAutoresizingMaskIntoConstraints = false

        let contentView = NSView(frame: window.contentRect(forFrameRect: window.frame))
        window.contentView = contentView

        webContentContainer.setContentHuggingPriority(.init(1), for: .horizontal)
        webContentContainer.setContentHuggingPriority(.init(1), for: .vertical)
        webContentContainer.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        webContentContainer.setContentCompressionResistancePriority(.init(1), for: .vertical)

        // Restrict `rootVisualEffect` strictly to the top chrome strip (Tab Strip + Toolbar +
        // Bookmarks Bar) as a bottom-most sibling so macOS behind-window vibrancy never bleeds
        // into the opaque CEF web content area below.
        contentView.addSubview(rootVisualEffect)
        // Brave-style vertical layering:
        // Layer 1 (Top): TabStripView -> Layer 2: UnifiedToolbarView -> Layer 3: BookmarksBarView -> Content
        contentView.addSubview(tabStripView)
        contentView.addSubview(toolbarView)
        contentView.addSubview(bookmarksBarView)
        contentView.addSubview(verticalTabSidebarView)
        contentView.addSubview(webContentContainer)
        // Mount pass-through (`hitTest -> nil`) Live Action cursor/HUD overlay directly above content.
        contentView.addSubview(liveActionOverlayView)
        // Mount interactive floating Find Bar above the pass-through overlay at top-right of content.
        contentView.addSubview(findBarView)

        let stripHeight = tabStripView.heightAnchor.constraint(equalToConstant: TabStripView.stripHeight)
        tabStripHeightConstraint = stripHeight

        NSLayoutConstraint.activate([
            rootVisualEffect.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            rootVisualEffect.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            rootVisualEffect.topAnchor.constraint(equalTo: contentView.topAnchor),
            rootVisualEffect.bottomAnchor.constraint(equalTo: bookmarksBarView.bottomAnchor),

            // Layer 1: Tab Strip at the very top (inline with macOS traffic lights, 78pt leading inset).
            tabStripView.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            tabStripView.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            tabStripView.topAnchor.constraint(equalTo: contentView.topAnchor),
            stripHeight,

            // Layer 2: Unified Toolbar directly below Tab Strip (starts at 10pt leading, or 78pt in Vertical Tabs mode).
            toolbarView.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            toolbarView.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            toolbarView.topAnchor.constraint(equalTo: tabStripView.bottomAnchor),
            toolbarView.heightAnchor.constraint(equalToConstant: UnifiedToolbarView.toolbarHeight),

            // Layer 3: Toggleable Bookmarks Bar directly below Toolbar (`28pt` visible / `0pt` hidden).
            bookmarksBarView.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            bookmarksBarView.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            bookmarksBarView.topAnchor.constraint(equalTo: toolbarView.bottomAnchor),

            // Optional Vertical Tabs Sidebar docked on the leading edge (width `0pt` hidden / `220pt` visible).
            verticalTabSidebarView.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            verticalTabSidebarView.topAnchor.constraint(equalTo: bookmarksBarView.bottomAnchor),
            verticalTabSidebarView.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),

            // Main Web Content + 44px Side Panel Rail container.
            webContentContainer.leadingAnchor.constraint(equalTo: verticalTabSidebarView.trailingAnchor),
            webContentContainer.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            webContentContainer.topAnchor.constraint(equalTo: bookmarksBarView.bottomAnchor),
            webContentContainer.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),

            liveActionOverlayView.leadingAnchor.constraint(equalTo: webContentContainer.leadingAnchor),
            liveActionOverlayView.trailingAnchor.constraint(equalTo: webContentContainer.trailingAnchor),
            liveActionOverlayView.topAnchor.constraint(equalTo: webContentContainer.topAnchor),
            liveActionOverlayView.bottomAnchor.constraint(equalTo: webContentContainer.bottomAnchor),

            findBarView.topAnchor.constraint(equalTo: webContentContainer.topAnchor, constant: 12),
            findBarView.trailingAnchor.constraint(equalTo: webContentContainer.trailingAnchor, constant: -16),
        ])
    }

    private func configureSprint3Integrations() {
        // 1. Mount 44px Native Side Panel Rail into the right slot (`0 / 44 / 44 + panelWidth`).
        attachSidePanelSlot(sidePanelController)
        sidePanelController.onEmergencyCancelAgent = { [weak self] in
            _ = self?.triggerEmergencyAgentCancel()
        }
        sidePanelController.activeMainTabProvider = { [weak self] in
            guard let self, let tab = self.tabManager.activeTab else { return nil }
            return SidePanelMainTabSnapshot(
                title: tab.title,
                url: tab.url,
                faviconURL: tab.faviconURL
            )
        }
        sidePanelController.onAddActiveMainTabToPanel = { [weak self] in
            guard let self, let tab = self.tabManager.activeTab else { return }
            _ = self.sidePanelController.addPinnedAppFromMainTab(
                title: tab.title,
                url: tab.url,
                faviconURL: tab.faviconURL
            )
        }
        sidePanelController.onSelectOraAI = { [weak self] in
            guard let self else { return }
            _ = OraMcpClientManager.shared.syncBuiltInFromRunningLocalServerIfAvailable()
            let oraView = self.ensureOraAISidebarView()
            self.sidePanelController.setCustomPanelView(oraView)
            oraView.notifyActiveTabChanged()
        }
        sidePanelController.onSelectMultiAiRelay = { [weak self] in
            guard let self else { return }
            let relayView = self.ensureMultiAiRelaySidebarView()
            self.sidePanelController.setRelayPanelView(relayView)
        }
        sidePanelController.onClickMcpBridgeButton = { [weak self] anchorView in
            self?.toggleSidePanelMcpBridgePopover(relativeTo: anchorView)
        }
        sidePanelMcpBridge.attach(
            runtime: LiveSidePanelMcpBridgeRuntime(
                bridgeProvider: { [weak self] in self?.dualTargetCdpBridge },
                sidePanelURLProvider: { [weak self] in self?.sidePanelController.currentUrl }
            )
        )
        sidePanelMcpBridge.onStatusDidChange = { [weak self] in
            self?.syncSidePanelMcpBridgeIndicator()
        }
        sidePanelController.onStateChanged = { [weak self] state in
            guard let self else { return }
            self.toolbarView.setSidePanelActive(state.isVisuallyVisible)
            let isRelayExpanded = state.isVisuallyVisible
                && state.layoutMode == .expanded
                && state.activeContentKind == .multiAiRelay
            self.toolbarView.setMultiAiRelayActive(isRelayExpanded || self.multiAiRelayPopoverController.isShown)
            let newWidth = state.effectiveTotalWidth
            if self.lastSidePanelEffectiveWidth != newWidth {
                self.lastSidePanelEffectiveWidth = newWidth
                self.webContentContainer.notifySidePanelLayoutDidChange()
            }
            self.refreshOverflowMenuStateIfShown()
        }
        toolbarView.setSidePanelActive(sidePanelController.isVisible)
        lastSidePanelEffectiveWidth = sidePanelController.state.effectiveTotalWidth

        // 2. Wire `DualTargetCdpBridge` across `TabManager` (main tabs) + `SidePanelController` (`@sidepanel`).
        let provider = ClosureDualTargetHostProvider(
            activeMainTab: { [weak self] in
                guard let self, let tab = self.tabManager.activeTab else { return nil }
                return DualTargetHostSnapshot(
                    targetID: tab.targetID,
                    kind: .mainTab,
                    url: tab.url,
                    title: tab.title,
                    isActive: true,
                    aiReadEnabled: true,
                    isTornDown: tab.isTornDown
                )
            },
            sidePanel: { [weak self] in
                guard let self, self.sidePanelController.hasLiveWebContents else { return nil }
                return DualTargetHostSnapshot(
                    targetID: DualTargetConstants.sidePanelTargetID,
                    kind: .sidePanel,
                    url: self.sidePanelController.currentUrl ?? AddressBarInputResolver.blankURL,
                    title: self.sidePanelController.currentTitle,
                    isActive: self.sidePanelController.isVisible,
                    aiReadEnabled: self.sidePanelController.isAiReadEnabled,
                    isTornDown: !self.sidePanelController.hasLiveWebContents
                )
            },
            allMainTabs: { [weak self] in
                guard let self else { return [] }
                let selectedID = self.tabManager.selectedTabID
                return self.tabManager.tabs.map { tab in
                    DualTargetHostSnapshot(
                        targetID: tab.targetID,
                        kind: .mainTab,
                        url: tab.url,
                        title: tab.title,
                        isActive: tab.id == selectedID,
                        aiReadEnabled: true,
                        isTornDown: tab.isTornDown
                    )
                }
            },
            cefHostHandle: { [weak self] targetID in
                guard let self else { return nil }
                if targetID == DualTargetConstants.sidePanelTargetID {
                    return self.sidePanelController.cefHostHandle
                }
                if targetID == DualTargetConstants.activeTabTargetID {
                    return self.tabManager.activeTab?.cefHost
                }
                if let tab = self.tabManager.tab(withTargetID: targetID) {
                    return tab.cefHost
                }
                return nil
            },
            activateTarget: { [weak self] targetID in
                guard let self else { return false }
                if targetID == DualTargetConstants.sidePanelTargetID {
                    guard self.sidePanelController.hasLiveWebContents else { return false }
                    self.sidePanelController.revealForCitation(excerpt: nil, animated: false)
                    return true
                }
                if targetID == DualTargetConstants.activeTabTargetID {
                    return self.tabManager.activeTab != nil
                }
                if let tab = self.tabManager.tab(withTargetID: targetID) {
                    return self.tabManager.selectTab(id: tab.id) != nil
                }
                return false
            },
            readerMarkdownFallback: { [weak self] targetID in
                self?.readerMarkdownFallbackProvider?(targetID)
            },
            onHighlightApplied: { [weak self] targetID, event in
                guard let self else { return false }
                if targetID == DualTargetConstants.sidePanelTargetID {
                    self.sidePanelController.revealForCitation(excerpt: event.excerpt, animated: false)
                    return true
                }
                // Non-intrusive: record highlight without stealing the user's currently viewed tab.
                self.lastMainTabHighlightEvent = event
                return true
            },
            navigateTarget: { [weak self] targetID, destinationURL in
                guard let self else { return false }
                if targetID == DualTargetConstants.sidePanelTargetID {
                    if self.sidePanelController.hasLiveWebContents {
                        return (try? self.sidePanelController.navigate(to: destinationURL)) != nil
                    } else {
                        return (try? self.sidePanelController.open(
                            url: destinationURL,
                            layoutMode: .expanded,
                            aiReadEnabled: nil,
                            animated: true
                        )) != nil
                    }
                }
                if targetID == "@new_tab" || targetID == "new_tab" {
                    // Always spawn AI-requested tabs in the background (`select: false`) and group them.
                    let created = self.tabManager.createTab(url: destinationURL, select: false)
                    self.markTabUnderAiControl(targetID: created.targetID, source: "AI")
                    return true
                }
                // Navigate the targeted tab directly in the background without switching user focus.
                let navigated = self.tabManager.navigateTabInBackground(targetID: targetID, to: destinationURL)
                if navigated {
                    self.markTabUnderAiControl(targetID: targetID, source: "AI")
                }
                return navigated
            }
        )
        dualTargetHostProvider = provider
        dualTargetCdpBridge.hostProvider = provider
        dualTargetCdpBridge.onAiTargetActivity = { [weak self] targetID, source in
            self?.markTabUnderAiControl(targetID: targetID, source: source)
        }
    }

    /// Marks the tab matching `targetID` as operated by an AI channel and groups it into the
    /// window's highlighted Brave/Chrome AI Control tab group without switching tabs or stealing focus.
    public func markTabUnderAiControl(targetID: String, source: String = "AI") {
        guard targetID != DualTargetConstants.sidePanelTargetID else { return }
        _ = tabManager.markTabUnderAiControl(targetID: targetID, source: source)
    }

    /// Dissolves the window's AI Control tab group and clears AI control highlights without closing tabs.
    public func dismissAiControlGroup() {
        tabManager.dismissAiControlGroup()
    }

    /// Wires BP-01/02/04/05/06/07 native AI engines, page event channels, and Session Bridge hooks.
    private func configureBlueprintIntegrations() {
        // 1. Generative Page Remodeling <-> CefLiveDebugBridge (`data-prism-remodel="1"`).
        intelligenceCoordinator.remodelEngine.onApplyRemodel = { [weak self] targetID, payload in
            guard let self,
                  let handle = self.resolveCefHostHandle(for: targetID),
                  let snapshot = self.dualTargetCdpBridge.resolveTargetSnapshot(for: targetID)
            else {
                return false
            }
            try self.cefLiveDebugBridge.applyPageRemodel(
                to: handle,
                url: snapshot.url,
                css: payload.css,
                script: payload.applyScript
            )
            return true
        }
        intelligenceCoordinator.remodelEngine.onClearRemodel = { [weak self] targetID, _ in
            guard let self, let handle = self.resolveCefHostHandle(for: targetID) else {
                return false
            }
            return self.cefLiveDebugBridge.clearPageRemodel(on: handle)
        }

        // 3. Cross-Tab Contradiction Radar & Dark Pattern X-Ray <-> Live CEF tabs.
        intelligenceCoordinator.radarEngine.onFocusSource = { [weak self] source in
            guard let self else { return }
            _ = self.dualTargetCdpBridge.activateTarget(targetID: source.targetID)
            if let handle = self.resolveCefHostHandle(for: source.targetID) {
                try? self.cefLiveDebugBridge.highlightAndScrollToExcerpt(
                    on: handle,
                    url: source.url,
                    excerpt: source.excerpt
                )
            }
            _ = self.dualTargetCdpBridge.highlightSourceExcerpt(
                targetID: source.targetID,
                excerpt: source.excerpt,
                citationIndex: 1,
                snippetAnchor: ResearchCitationParser.makeSnippetAnchor(for: source.excerpt)
            )
        }
        intelligenceCoordinator.radarEngine.onApplyXRayScript = { [weak self] targetID, script, _ in
            guard let self else { return false }
            let paramsJSON: String
            if let data = try? JSONSerialization.data(
                withJSONObject: ["expression": script, "returnByValue": true],
                options: []
            ), let encoded = String(data: data, encoding: .utf8) {
                paramsJSON = encoded
            } else {
                return false
            }
            let record = try self.dualTargetCdpBridge.dispatchCdpSync(
                targetID: targetID,
                method: "Runtime.evaluate",
                paramsJSON: paramsJSON,
                enforceAiPolicy: true
            )
            return record.messageID > 0 || (record.response?.ok ?? false)
        }

        // 4. Silent Video Timeline Assistant <-> CefLiveDebugBridge `<video>` seek.
        intelligenceCoordinator.videoAssistant.onSeekToSeconds = { [weak self] seconds in
            guard let self,
                  let tab = self.tabManager.activeTab,
                  let handle = tab.cefHost
            else {
                return
            }
            try? self.cefLiveDebugBridge.seekVideo(on: handle, url: tab.url, toSeconds: seconds)
        }
        intelligenceCoordinator.videoAssistant.onExecuteSeekScript = { [weak self] targetID, script in
            guard let self else { return false }
            guard let data = try? JSONSerialization.data(
                withJSONObject: ["expression": script, "returnByValue": true],
                options: []
            ), let paramsJSON = String(data: data, encoding: .utf8) else {
                return false
            }
            let record = try self.dualTargetCdpBridge.dispatchCdpSync(
                targetID: targetID,
                method: "Runtime.evaluate",
                paramsJSON: paramsJSON,
                enforceAiPolicy: true
            )
            return record.messageID > 0
        }
    }

    private func resolveCefHostHandle(for targetID: String) -> OpaquePointer? {
        if targetID == DualTargetConstants.sidePanelTargetID {
            return sidePanelController.cefHostHandle
        }
        if targetID == DualTargetConstants.activeTabTargetID {
            return tabManager.activeTab?.cefHost
        }
        return tabManager.tab(withTargetID: targetID)?.cefHost
    }

    private func attachLiveDebugObserversIfNeeded(for tab: TabItem) {
        guard !tab.isInternalPage, let handle = tab.cefHost else { return }
        let key = UInt(bitPattern: handle)
        guard observedDebugHostAddresses.insert(key).inserted else { return }

        let tabID = tab.id
        let targetID = tab.targetID
        cefLiveDebugBridge.observePageEvents(on: handle) { [weak self] event in
            guard let self else { return }
            let liveTab = self.tabManager.tabs.first(where: { $0.id == tabID })
            self.handleCefPageEvent(event, tab: liveTab, targetID: targetID)
        }
    }

    /// Public entrypoint routing live page events (`CefPageEvent`) into Selection Action Bar,
    /// Watch-Me-Once ActionRecorderEngine, VideoTimelineAssistant, and Session Bridge DOM hub.
    public func dispatchLivePageEvent(_ event: CefPageEvent, forTabID tabID: UUID? = nil) {
        let resolvedTab: TabItem?
        if let tabID {
            resolvedTab = tabManager.tabs.first(where: { $0.id == tabID })
        } else {
            resolvedTab = tabManager.activeTab
        }
        let targetID = resolvedTab?.targetID ?? DualTargetConstants.activeTabTargetID
        handleCefPageEvent(event, tab: resolvedTab, targetID: targetID)
    }

    private func resolveRecorderNodeID(
        forTabID tabID: UUID,
        pageURL: String,
        selector: String,
        tagName: String,
        inputType: String
    ) -> UInt32 {
        if lastRecordedPageURLByTab[tabID] != pageURL {
            lastRecordedPageURLByTab[tabID] = pageURL
            recorderNodeIDByTabAndSelector[tabID] = [:]
            nextRecorderNodeIDByTab[tabID] = 1
        }
        let trimmedSelector = selector.trimmingCharacters(in: .whitespacesAndNewlines)
        let key = trimmedSelector.isEmpty
            ? "__tag:\(tagName.lowercased()):\(inputType.lowercased())"
            : trimmedSelector
        if let existing = recorderNodeIDByTabAndSelector[tabID]?[key], existing > 0 {
            return existing
        }
        let assigned = max(nextRecorderNodeIDByTab[tabID] ?? 1, 1)
        nextRecorderNodeIDByTab[tabID] = assigned &+ 1
        var table = recorderNodeIDByTabAndSelector[tabID] ?? [:]
        table[key] = assigned
        recorderNodeIDByTabAndSelector[tabID] = table
        return assigned
    }

    private func handleCefPageEvent(_ event: CefPageEvent, tab: TabItem?, targetID: String) {
        switch event {
        case .selection:
            // Floating selection action bar permanently removed so webpage typing & IME never
            // suffer sticky floating overlays or keyup DOM reflow / IPC overhead.
            break

        case .recorderAction(let payload):
            guard actionRecorderEngine.isRecording else { return }
            let pageURL = payload.pageURL.isEmpty ? (tab?.url ?? "") : payload.pageURL
            let rawLowerType = payload.actionType.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let normalizedAction: String
            if rawLowerType == "keydown" {
                normalizedAction = "press_key"
            } else if rawLowerType == "change" && payload.tagName.lowercased() == "select" {
                normalizedAction = "select"
            } else {
                normalizedAction = rawLowerType
            }

            let resolvedNodeID: UInt32
            if let tabID = tab?.id {
                resolvedNodeID = resolveRecorderNodeID(
                    forTabID: tabID,
                    pageURL: pageURL,
                    selector: payload.selector,
                    tagName: payload.tagName,
                    inputType: payload.inputType
                )
            } else {
                resolvedNodeID = 1
            }

            let mapped: [String: Any] = [
                "action": normalizedAction,
                "node_id": Int(resolvedNodeID),
                "selector": payload.selector,
                "label": payload.tagName,
                "input_type": payload.inputType,
                "value": payload.value,
                "text": payload.value,
                "option": payload.value,
                "is_sensitive": payload.valueRedacted,
                "key": payload.key,
                "direction": payload.scrollY < 0 ? "up" : "down",
                "amount": Int(abs(payload.scrollY)),
                "page_url": pageURL,
            ]
            if let data = try? JSONSerialization.data(withJSONObject: mapped, options: []) {
                _ = try? actionRecorderEngine.recordBridgeEventJSON(
                    data,
                    fallbackPageURL: pageURL,
                    target: .activeTab,
                    policy: coreService.getSecurityPolicy()
                )
            }

        case .videoState(let payload):
            guard payload.hasVideo else { return }
            let url = payload.pageURL.isEmpty ? (tab?.url ?? "") : payload.pageURL
            let metadata = VideoPageMetadata(
                targetID: targetID,
                url: url,
                title: payload.title.isEmpty ? (tab?.title ?? "影片") : payload.title,
                durationSeconds: payload.durationSeconds,
                currentSeconds: payload.currentTimeSeconds,
                chapters: payload.chapters.map { VideoChapter(title: $0.title, startSeconds: $0.startSeconds) },
                captions: payload.subtitles.map {
                    VideoCaptionCue(startSeconds: $0.startSeconds, endSeconds: $0.endSeconds, text: $0.text)
                }
            )
            _ = intelligenceCoordinator.videoAssistant.updateVideoContext(metadata)

        case .domMutation(let payload):
            AuthenticatedSessionBridgeServer.shared.recordDomMutationEvent(payload, targetID: targetID)

        case .custom(let rawJSON):
            handleCustomPageEventJSON(rawJSON, from: tab)
        }
    }

    private func handleCustomPageEventJSON(_ rawJSON: String, from tab: TabItem?) {
        guard let data = rawJSON.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data, options: []) as? [String: Any],
              let kind = json["kind"] as? String
        else {
            return
        }

        if kind == "cws_install_request"
            || kind == "cws_remove_request"
            || kind == "cws_relaunch_request"
        {
            let extID = (json["extension_id"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased() ?? ""
            guard ChromeExtensionManager.isValidExtensionID(extID) else { return }

            // Security gate [CR-EXT02-1]: only honor CWS actions originating from a real
            // Chrome Web Store detail tab whose verified URL matches `extID`. Never trust `page_url`
            // or `page_title` supplied inside the untrusted page JS payload.
            guard let sourceTab = tab,
                  !sourceTab.isInternalPage,
                  let verifiedStore = ChromeExtensionManager.detectChromeWebStorePage(
                      url: sourceTab.url,
                      title: sourceTab.title
                  ),
                  verifiedStore.extensionID == extID
            else {
                return
            }

            let trustedPageURL = sourceTab.url
            let trustedPageTitle = sourceTab.title
            extensionManager.updateActivePage(url: trustedPageURL, title: trustedPageTitle)

            if kind == "cws_relaunch_request" {
                notificationCenter.post(name: .prismRequestAppRelaunch, object: nil)
                if notificationCenter !== NotificationCenter.default {
                    NotificationCenter.default.post(name: .prismRequestAppRelaunch, object: nil)
                }
                return
            }

            if kind == "cws_remove_request" {
                if extensionPopupController.activeExtensionID == extID {
                    extensionPopupController.close()
                }
                extensionManager.removeExtension(id: extID)
                toolbarView.updatePinnedExtensions(extensionManager.pinnedExtensions)
                updateToolbarExtensionStoreIndicator(for: extensionManager.detectedStorePage)
                syncChromeWebStoreUIForOpenTabs()
                return
            }

            let isAlreadyInstallingThis = extensionManager.installState.isBusy
                && extensionManager.installState.activeExtensionID == extID
            if !isAlreadyInstallingThis && !extensionManager.isInstalled(extensionID: extID) {
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.syncChromeWebStoreUIForOpenTabs()
                    if let installed = try? await self.extensionManager.installFromWebStore(
                        input: extID,
                        sourceURL: trustedPageURL
                    ) {
                        self.toolbarView.updatePinnedExtensions(self.extensionManager.pinnedExtensions)
                        self.updateToolbarExtensionStoreIndicator(for: self.extensionManager.detectedStorePage)
                        self.syncChromeWebStoreUIForOpenTabs()
                        if let activeTab = self.tabManager.activeTab,
                           let handle = activeTab.cefHost,
                           !activeTab.isInternalPage,
                           ChromeExtensionManager.detectChromeWebStorePage(url: activeTab.url, title: activeTab.title) == nil
                        {
                            _ = self.extensionManager.applyMatchingContentScripts(
                                to: handle,
                                pageURL: activeTab.url
                            )
                        }
                        _ = installed
                    } else {
                        self.syncChromeWebStoreUIForOpenTabs()
                    }
                }
            }

            presentExtensionsPopover(relativeTo: toolbarView.extensionsAnchorView)
        }
    }

    private func installActivePageHooksIfNeeded(for tab: TabItem) {
        guard !tab.isInternalPage,
              !tab.isLoading,
              let handle = tab.cefHost,
              let parsed = URL(string: tab.url),
              let scheme = parsed.scheme?.lowercased(),
              scheme == "http" || scheme == "https"
        else {
            return
        }
        guard !dualTargetCdpBridge.isZeroAiBlocked(url: tab.url) else { return }

        if actionRecorderEngine.isRecording {
            try? cefLiveDebugBridge.installActionRecorder(on: handle, url: tab.url, enabled: true)
        }
    }

    /// Deduplicated, non-blocking memory hints scheduler for `didSelectTab` / `didUpdateTab` hot paths.
    /// Avoids re-running full SQLite FTS5/TF-IDF scans on every title/ad-block/favicon update.
    private func scheduleActiveTabMemoryHintsIfNeeded(force: Bool = false) {
        guard !isIncognito,
              let tab = tabManager.activeTab,
              !tab.isInternalPage,
              !dualTargetCdpBridge.isZeroAiBlocked(url: tab.url)
        else {
            memoryHintsTask?.cancel()
            memoryHintsTask = nil
            lastMemoryHintsKey = nil
            if !activeMemoryHints.isEmpty {
                activeMemoryHints = []
            }
            if !oraAIMemoryBannerModel.hints.isEmpty {
                oraAIMemoryBannerModel.hints = []
            }
            return
        }

        // Wait until page finishes loading before querying memory to avoid redundant mid-load scans.
        if tab.isLoading && !force {
            return
        }

        let currentKey = (tabID: tab.id, url: tab.url, loadEndCount: tab.loadEndCount)
        if !force,
           let last = lastMemoryHintsKey,
           last.tabID == currentKey.tabID,
           last.url == currentKey.url,
           last.loadEndCount == currentKey.loadEndCount
        {
            return
        }
        lastMemoryHintsKey = currentKey

        // Keep in-memory test stores synchronous and deterministic; move persistent SQLite stores off the main thread.
        if browsingMemoryStore.storageFilePath == ":memory:" {
            refreshActiveTabMemoryHints()
            return
        }

        let tabID = tab.id
        let url = tab.url
        let title = tab.title
        let policy = coreService.getSecurityPolicy()
        let store = browsingMemoryStore
        let incognito = isIncognito

        memoryHintsTask?.cancel()
        memoryHintsTask = Task { [weak self] in
            let hints: [LocalMemoryRelationHint] = await Task.detached(priority: .utility) {
                store.findRelatedAndConflictingMemories(
                    forURL: url,
                    title: title,
                    content: title,
                    isIncognito: incognito,
                    securityPolicy: policy,
                    limit: 4
                )
            }.value
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard let self,
                      self.tabManager.selectedTabID == tabID,
                      self.tabManager.activeTab?.url == url
                else {
                    return
                }
                self.activeMemoryHints = hints
                self.oraAIMemoryBannerModel.hints = hints
            }
        }
    }

    /// Refreshes proactive related/conflicting local browsing memories for the active tab and
    /// updates the Ora AI sidebar's top `RelatedMemoryBannerCard` without rebuilding the sidebar view.
    public func refreshActiveTabMemoryHints() {
        guard !isIncognito,
              let tab = tabManager.activeTab,
              !tab.isInternalPage,
              !dualTargetCdpBridge.isZeroAiBlocked(url: tab.url)
        else {
            activeMemoryHints = []
            oraAIMemoryBannerModel.hints = []
            return
        }

        let excerpt: String
        if let readResp = try? dualTargetCdpBridge.readPage(
            targetID: tab.targetID,
            mode: .reader,
            deltaSinceRev: nil,
            maxTokens: 1024
        ) {
            excerpt = readResp.content
        } else {
            excerpt = tab.title
        }

        let hints = browsingMemoryStore.findRelatedAndConflictingMemories(
            forURL: tab.url,
            title: tab.title,
            content: excerpt,
            isIncognito: isIncognito,
            securityPolicy: coreService.getSecurityPolicy(),
            limit: 4
        )
        activeMemoryHints = hints
        oraAIMemoryBannerModel.hints = hints
    }

    /// Builds live `WorkflowRecorderActions` wired to this window's active CEF host,
    /// `CefLiveDebugBridge` DOM replay executor, and native `NSPanel` Red-action approval gate.
    public func makeWorkflowRecorderActions() -> WorkflowRecorderActions {
        WorkflowRecorderActions(
            onStartRecording: { [weak self] in
                guard let self else { return }
                self.toolbarView.setWorkflowRecordingActive(true)
                if let tab = self.tabManager.activeTab,
                   let handle = tab.cefHost,
                   !tab.isInternalPage
                {
                    try? self.cefLiveDebugBridge.installActionRecorder(on: handle, url: tab.url, enabled: true)
                }
            },
            onStopRecording: { [weak self] in
                guard let self else { return }
                self.toolbarView.setWorkflowRecordingActive(false)
                if let tab = self.tabManager.activeTab,
                   let handle = tab.cefHost,
                   !tab.isInternalPage
                {
                    try? self.cefLiveDebugBridge.installActionRecorder(on: handle, url: tab.url, enabled: false)
                }
            },
            onCurrentPageURL: { [weak self] in
                self?.tabManager.activeTab?.url
            },
            onDidPublishTool: { [weak self] _ in
                self?._settingsViewModel?.refreshCustomMcpTools()
            },
            onExecuteLiveAction: { [weak self] action in
                guard let self else {
                    throw ActionRecorderError.coreExecutionFailed("瀏覽器視窗已關閉，無法重播。")
                }
                return try self.executeLiveRecordedWorkflowAction(action)
            },
            onRequestRedActionApproval: { [weak self] action in
                guard let self else { return false }
                return self.requestWorkflowRedActionApproval(for: action)
            }
        )
    }

    private func executeLiveRecordedWorkflowAction(_ action: RecordedBrowserAction) throws -> String {
        switch action.target {
        case .sidePanel:
            guard let handle = sidePanelController.cefHostHandle,
                  !prism_cef_host_is_torn_down(handle)
            else {
                throw ActionRecorderError.coreExecutionFailed("側邊欄目前沒有可用的活體網頁。")
            }
            let currentURL = sidePanelController.currentUrl ?? ""
            return try cefLiveDebugBridge.executeLiveRecordedAction(
                on: handle,
                currentURL: currentURL,
                action: action
            )
        case .activeTab:
            guard let tab = tabManager.activeTab,
                  !tab.isInternalPage,
                  let handle = tab.cefHost,
                  !prism_cef_host_is_torn_down(handle)
            else {
                throw ActionRecorderError.coreExecutionFailed("目前分頁不是可重播的活體網頁（請切換到目標網頁後再重播）。")
            }
            return try cefLiveDebugBridge.executeLiveRecordedAction(
                on: handle,
                currentURL: tab.url,
                action: action
            )
        }
    }

    private func requestWorkflowRedActionApproval(for action: RecordedBrowserAction) -> Bool {
        // Fail-closed: never silently approve a Red-tier action without an active native presenter.
        guard let presenter = redActionPresenter else {
            return false
        }
        let resolvedURL: String
        if let actionURL = action.pageURL, !actionURL.isEmpty {
            resolvedURL = actionURL
        } else if action.target == .sidePanel {
            resolvedURL = sidePanelController.currentUrl ?? ""
        } else {
            resolvedURL = tabManager.activeTab?.url ?? ""
        }
        let targetDomain = URL(string: resolvedURL)?.host ?? resolvedURL

        let elementLabel: String?
        switch action.kind {
        case let .click(_, selector, label):
            elementLabel = label ?? selector
        case let .type(_, _, fieldName, _, _):
            elementLabel = fieldName
        case let .select(_, _, label):
            elementLabel = label
        default:
            elementLabel = nil
        }

        let prompt = RedActionPrompt(
            promptId: "prism-workflow-replay-\(UUID().uuidString.prefix(8))",
            targetDomain: targetDomain,
            actionSummary: action.displaySummary,
            elementLabel: elementLabel,
            sourceOrigin: nil,
            isCrossOriginTaint: false
        )
        return presenter.presentConfirmation(for: prompt)
    }

    /// Toggles the native Watch-Me-Once / Web-to-MCP workflow recorder popover.
    public func toggleWorkflowRecorderPopover(relativeTo anchorView: NSView? = nil) {
        guard toolbarView.isWorkflowRecorderButtonVisible else { return }
        let targetAnchor = anchorView ?? toolbarView.workflowRecorderAnchorView
        guard targetAnchor.window != nil else { return }
        releaseAllCefFocus()
        let actions = makeWorkflowRecorderActions()
        workflowRecorderPopoverController.toggle(
            relativeTo: targetAnchor,
            preferredEdge: .minY,
            recorder: actionRecorderEngine,
            registry: .shared,
            coreService: coreService,
            actions: actions
        )
    }

    /// Toggles the native Multi-AI Tab Relay popover anchored to the unified toolbar button.
    public func toggleMultiAiRelayPopover(relativeTo anchorView: NSView? = nil) {
        let targetAnchor = anchorView ?? toolbarView.multiAiRelayAnchorView
        guard targetAnchor.window != nil else { return }
        releaseAllCefFocus()
        multiAiRelayPopoverController.onVisibilityChanged = { [weak self] shown in
            self?.toolbarView.setMultiAiRelayActive(shown)
        }
        let transport = LiveBrowserRelayTransport(bridgeProvider: { [weak self] in
            self?.dualTargetCdpBridge
        })
        multiAiRelayPopoverController.toggle(
            relativeTo: targetAnchor,
            engine: multiAiRelayEngine,
            transport: transport,
            onSendSummaryToOra: { [weak self] transcriptMarkdown in
                guard let self else { return }
                self.multiAiRelayPopoverController.close()
                self.sidePanelController.showOraAIPanel(animated: true)
                let oraView = self.ensureOraAISidebarView()
                self.sidePanelController.setCustomPanelView(oraView)
                let summaryPrompt = "請統整以下多 AI 跨分頁互聊紀錄的核心共識、分歧點與可執行結論：\n\n" + transcriptMarkdown
                oraView.viewModel.activeConversation.messages.append(
                    OraAIMessage(role: .user, content: summaryPrompt)
                )
                oraView.viewModel.activeConversation.updatedAt = Date()
                oraView.viewModel.configStore.upsertConversation(oraView.viewModel.activeConversation)
                oraView.notifyActiveTabChanged()
            }
        )
    }

    private func configureToolbarContextMenuCallbacks() {
        aiToolboxPanelController.onWillPresent = { [weak self] in
            self?.releaseAllCefFocus()
        }
        aiToolboxPanelController.onDidClose = { [weak self] in
            self?.toolbarView.setAiToolboxActive(false)
        }
        toolbarView.onToggleAiToolboxVisibility = { [weak self] visible in
            guard let self else { return }
            self.applyToolbarAiToolboxVisibility(visible, persistAndBroadcast: true)
        }
        toolbarView.onToggleWorkflowRecorderVisibility = { [weak self] visible in
            guard let self else { return }
            self.applyToolbarWorkflowRecorderVisibility(visible, persistAndBroadcast: true)
        }
        toolbarView.onOpenToolbarAppearanceSettings = { [weak self] in
            self?.openSettingsInTab(selecting: .appearance)
        }
    }

    private func applyToolbarAiToolboxVisibility(_ visible: Bool, persistAndBroadcast: Bool) {
        toolbarView.setAiToolboxButtonVisible(visible)
        if !visible {
            aiToolboxPanelController.close()
            toolbarView.setAiToolboxActive(false)
        }
        if persistAndBroadcast {
            let store = BrowserPreferencesStore(userDefaults: preferencesStore)
            store.saveShowAiToolboxButton(visible)
            BrowserPreferencesBroadcast.postToolbarButtonsVisibilityChanged(
                showAiToolboxButton: visible,
                showWorkflowRecorderButton: toolbarView.isWorkflowRecorderButtonVisible,
                center: notificationCenter
            )
        }
    }

    private func applyToolbarWorkflowRecorderVisibility(_ visible: Bool, persistAndBroadcast: Bool) {
        toolbarView.setWorkflowRecorderButtonVisible(visible)
        if !visible {
            workflowRecorderPopoverController.close()
        }
        if persistAndBroadcast {
            let store = BrowserPreferencesStore(userDefaults: preferencesStore)
            store.saveShowWorkflowRecorderButton(visible)
            BrowserPreferencesBroadcast.postToolbarButtonsVisibilityChanged(
                showAiToolboxButton: toolbarView.isAiToolboxButtonVisible,
                showWorkflowRecorderButton: visible,
                center: notificationCenter
            )
        }
    }

    private func configureWebContainerCallbacks() {
        webContentContainer.onSwipeBack = { [weak self] in
            self?.tabManager.goBackActiveTab()
        }
        webContentContainer.onSwipeForward = { [weak self] in
            self?.tabManager.goForwardActiveTab()
        }
        webContentContainer.onEmergencyCancelAgent = { [weak self] in
            self?.handleEscapeKeyAction()
        }
    }

    private func subscribeToBroadcastNotifications() {
        let securityToken = notificationCenter.addObserver(
            forName: SecurityPolicyBroadcast.didChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.refreshGuardRelaxedBadge(animated: true)
                self?._settingsViewModel?.refreshSecurityPolicy()
            }
        }
        observerBox.add(securityToken)

        let hibernationToken = notificationCenter.addObserver(
            forName: TabHibernationCoordinator.configurationDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let isEnabled = notification.userInfo?[TabHibernationCoordinator.enabledUserInfoKey] as? Bool
            let idleTimeout = notification.userInfo?[TabHibernationCoordinator.idleTimeoutSecondsUserInfoKey] as? TimeInterval
            MainActor.assumeIsolated {
                guard let self else { return }
                var updated = self.tabManager.hibernationCoordinator.configuration
                if let isEnabled {
                    updated.isEnabled = isEnabled
                }
                if let idleTimeout {
                    updated.idleTimeoutSeconds = idleTimeout
                }
                self.tabManager.hibernationCoordinator.updateConfiguration(updated)
            }
        }
        observerBox.add(hibernationToken)

        let searchEngineToken = notificationCenter.addObserver(
            forName: SearchEnginePreferenceBroadcast.didChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let raw = notification.userInfo?[SearchEnginePreferenceBroadcast.engineRawValueUserInfoKey] as? String
            MainActor.assumeIsolated {
                guard let self, !self.isIncognito, let raw, let engine = SearchEnginePreference(rawValue: raw) else { return }
                self.tabManager.defaultSearchEngine = engine
                if self.tabManager.activeTab?.isNewTabPage == true {
                    self.syncActiveTabInternalPage()
                }
            }
        }
        observerBox.add(searchEngineToken)

        let bookmarksToken = notificationCenter.addObserver(
            forName: BookmarkHistoryBroadcast.didChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let sourceStoreID = notification.userInfo?[BookmarkHistoryBroadcast.sourceStoreIDUserInfoKey] as? UInt
            MainActor.assumeIsolated {
                guard let self else { return }
                // Skip redundant 27 MB `reloadFromDisk()` when this window's own store originated the mutation.
                if sourceStoreID == nil || sourceStoreID != self.bookmarkHistoryStore.storeIdentity {
                    try? self.bookmarkHistoryStore.reloadFromDisk()
                }
                self.bookmarksBarView.refreshIfNeeded(from: self.bookmarkHistoryStore)
                self.syncToolbarWithActiveTab()
                if let activeTab = self.tabManager.activeTab,
                   activeTab.isNewTabPage || activeTab.isHistoryPage || activeTab.isBookmarksPage
                {
                    self.syncActiveTabInternalPage()
                }
                self.refreshOverflowMenuStateIfShown()
            }
        }
        observerBox.add(bookmarksToken)

        let bookmarksModeToken = notificationCenter.addObserver(
            forName: BraveAppearanceBroadcast.didChangeBookmarksBarDisplayModeNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let rawMode = notification.userInfo?[BraveAppearanceBroadcast.bookmarksBarDisplayModeUserInfoKey] as? String
            MainActor.assumeIsolated {
                guard let self, let rawMode, let mode = BookmarksBarDisplayMode(rawValue: rawMode) else { return }
                self.bookmarksBarDisplayMode = mode
                self.applyEffectiveBookmarksBarVisibility(animated: true)
                self.refreshOverflowMenuStateIfShown()
            }
        }
        observerBox.add(bookmarksModeToken)

        let tabSearchToken = notificationCenter.addObserver(
            forName: BraveAppearanceBroadcast.didChangeShowTabSearchButtonNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let enabled = notification.userInfo?[BraveAppearanceBroadcast.isEnabledUserInfoKey] as? Bool
            MainActor.assumeIsolated {
                guard let self, let enabled else { return }
                self.tabStripView.isTabSearchButtonVisible = enabled
            }
        }
        observerBox.add(tabSearchToken)

        let homeButtonToken = notificationCenter.addObserver(
            forName: BraveAppearanceBroadcast.didChangeShowHomeButtonNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let enabled = notification.userInfo?[BraveAppearanceBroadcast.isEnabledUserInfoKey] as? Bool
            MainActor.assumeIsolated {
                guard let self, let enabled else { return }
                self.toolbarView.setHomeButtonVisible(enabled)
            }
        }
        observerBox.add(homeButtonToken)

        let shieldsCountToken = notificationCenter.addObserver(
            forName: BraveAppearanceBroadcast.didChangeShowShieldsBlockedCountNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let enabled = notification.userInfo?[BraveAppearanceBroadcast.isEnabledUserInfoKey] as? Bool
            MainActor.assumeIsolated {
                guard let self, let enabled else { return }
                self.toolbarView.setShieldsBadgeCountVisible(enabled)
            }
        }
        observerBox.add(shieldsCountToken)

        let themeModeToken = notificationCenter.addObserver(
            forName: BrowserPreferencesBroadcast.didChangeThemeModeNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let rawTheme = notification.userInfo?[BrowserPreferencesBroadcast.themeModeUserInfoKey] as? String
            MainActor.assumeIsolated {
                guard let self, let rawTheme, let mode = BrowserThemeMode(rawValue: rawTheme) else { return }
                mode.applyToApplication()
                self.window?.appearance = mode.nsAppearance
            }
        }
        observerBox.add(themeModeToken)

        let contentPrefsToken = notificationCenter.addObserver(
            forName: BrowserPreferencesBroadcast.didChangeContentPreferencesNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let useAurora = notification.userInfo?[BrowserPreferencesBroadcast.newTabUseAuroraBackgroundUserInfoKey] as? Bool
            let showStats = notification.userInfo?[BrowserPreferencesBroadcast.newTabShowStatsCardUserInfoKey] as? Bool
            let showQuick = notification.userInfo?[BrowserPreferencesBroadcast.newTabShowQuickAccessCardUserInfoKey] as? Bool
            MainActor.assumeIsolated {
                guard let self else { return }
                if let useAurora { self.newTabUseAuroraBackground = useAurora }
                if let showStats { self.newTabShowStatsCard = showStats }
                if let showQuick { self.newTabShowQuickAccessCard = showQuick }
                if self.tabManager.activeTab?.isNewTabPage == true {
                    self.syncActiveTabInternalPage()
                }
            }
        }
        observerBox.add(contentPrefsToken)

        let downloadPrefsToken = notificationCenter.addObserver(
            forName: BrowserPreferencesBroadcast.didChangeDownloadPreferencesNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let directoryPath = notification.userInfo?[BrowserPreferencesBroadcast.downloadDirectoryPathUserInfoKey] as? String
            let askBeforeSave = notification.userInfo?[BrowserPreferencesBroadcast.askWhereToSaveBeforeDownloadUserInfoKey] as? Bool
            MainActor.assumeIsolated {
                guard let self else { return }
                if let directoryPath, !directoryPath.isEmpty,
                   self.downloadManager.downloadDirectoryPath != directoryPath
                {
                    self.downloadManager.downloadDirectoryPath = directoryPath
                }
                if let askBeforeSave,
                   self.downloadManager.askWhereToSaveBeforeDownload != askBeforeSave
                {
                    self.downloadManager.askWhereToSaveBeforeDownload = askBeforeSave
                }
                if self.tabManager.activeTab?.isDownloadsPage == true {
                    self.syncActiveTabInternalPage()
                }
            }
        }
        observerBox.add(downloadPrefsToken)

        let languagesToken = notificationCenter.addObserver(
            forName: BrowserPreferencesBroadcast.didChangeLanguagesNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let acceptCSV = notification.userInfo?[BrowserPreferencesBroadcast.acceptLanguageCSVUserInfoKey] as? String
            let preferredLangs = notification.userInfo?[BrowserPreferencesBroadcast.preferredLanguagesUserInfoKey] as? [String]
            let displayLangRaw = notification.userInfo?[BrowserPreferencesBroadcast.interfaceDisplayLanguageUserInfoKey] as? String
            MainActor.assumeIsolated {
                if let acceptCSV, !acceptCSV.isEmpty {
                    acceptCSV.withCString { cLanguages in
                        prism_cef_runtime_set_accept_languages(cLanguages)
                    }
                }
                if let displayLangRaw, !displayLangRaw.isEmpty {
                    BrowserLocalization.shared.setLanguageCode(displayLangRaw, persist: false)
                } else if let preferredLangs, !preferredLangs.isEmpty {
                    BrowserLocalization.shared.syncFromPreferredLanguages(preferredLangs)
                }
                self?.syncActiveTabInternalPage()
                self?.refreshOverflowMenuStateIfShown()
            }
        }
        observerBox.add(languagesToken)

        let localeChangeToken = notificationCenter.addObserver(
            forName: .prismLocaleDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.bookmarksBarView.refreshLocalizedLabels()
                self.syncActiveTabInternalPage()
                self.refreshOverflowMenuStateIfShown()
            }
        }
        observerBox.add(localeChangeToken)

        let showAllBookmarksToken = notificationCenter.addObserver(
            forName: BrowserPreferencesBroadcast.didChangeShowAllBookmarksButtonNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let visible = notification.userInfo?[BrowserPreferencesBroadcast.showAllBookmarksButtonUserInfoKey] as? Bool
            MainActor.assumeIsolated {
                guard let self, let visible else { return }
                self.showAllBookmarksButton = visible
                self.bookmarksBarView.setAllBookmarksButtonVisible(visible)
            }
        }
        observerBox.add(showAllBookmarksToken)

        let popoverTextInputToken = notificationCenter.addObserver(
            forName: .prismPopoverWillPresentTextInput,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let sourceWindow = notification.object as? NSWindow
            MainActor.assumeIsolated {
                guard let self else { return }
                if sourceWindow == nil || sourceWindow === self.window {
                    self.releaseAllCefFocus()
                }
            }
        }
        observerBox.add(popoverTextInputToken)

        if let hostWindow = self.window {
            let resignKeyToken = NotificationCenter.default.addObserver(
                forName: NSWindow.didResignKeyNotification,
                object: hostWindow,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, let hostWin = self.window else { return }
                    let immediateDecision = Self.evaluateCefFocusReleaseOnHostResignKey(
                        hostWindow: hostWin,
                        currentKeyWindow: NSApp?.keyWindow,
                        appIsActive: NSApp?.isActive ?? false
                    )
                    switch immediateDecision {
                    case .keepFocus:
                        return
                    case .releaseImmediately:
                        self.releaseAllCefFocus()
                    case .deferUntilKeyHandoffSettles:
                        // During AppKit window key handoff (e.g. `hostWin` -> `chromeChildWindow`
                        // or macOS IME/Caps Lock input source transitions), `NSApp.keyWindow` is
                        // transiently `nil` inside `didResignKeyNotification`. Re-evaluate on the
                        // next run-loop turn once the destination key window has settled so we
                        // never disrupt an active CEF `RenderWidgetHostViewCocoa` IME session.
                        DispatchQueue.main.async { [weak self] in
                            MainActor.assumeIsolated {
                                guard let self, let settledHost = self.window else { return }
                                let settledDecision = Self.evaluateCefFocusReleaseOnHostResignKey(
                                    hostWindow: settledHost,
                                    currentKeyWindow: NSApp?.keyWindow,
                                    appIsActive: NSApp?.isActive ?? false
                                )
                                if settledDecision == .releaseImmediately {
                                    self.releaseAllCefFocus()
                                }
                            }
                        }
                    }
                }
            }
            systemObserverBox.add(resignKeyToken)
        }

        let defaultZoomToken = notificationCenter.addObserver(
            forName: BrowserPreferencesBroadcast.didChangeDefaultZoomNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let zoomPercent = notification.userInfo?[BrowserPreferencesBroadcast.defaultPageZoomPercentUserInfoKey] as? Int
            let fontSizePt = notification.userInfo?[BrowserPreferencesBroadcast.defaultFontSizePtUserInfoKey] as? Int
            MainActor.assumeIsolated {
                guard let self else { return }
                if let zoomPercent {
                    self.applyDefaultPageZoomPercent(zoomPercent)
                }
                if let fontSizePt {
                    self.applyFontSizes(defaultFontSizePt: fontSizePt, minimumFontSizePt: self.minimumFontSizePt)
                }
            }
        }
        observerBox.add(defaultZoomToken)

        let accessibilityToken = notificationCenter.addObserver(
            forName: BrowserPreferencesBroadcast.didChangeAccessibilityPreferencesNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let minFontSizePt = notification.userInfo?[BrowserPreferencesBroadcast.minimumFontSizePtUserInfoKey] as? Int
            MainActor.assumeIsolated {
                guard let self, let minFontSizePt else { return }
                self.applyFontSizes(defaultFontSizePt: self.defaultFontSizePt, minimumFontSizePt: minFontSizePt)
            }
        }
        observerBox.add(accessibilityToken)

        let homeDestinationToken = notificationCenter.addObserver(
            forName: BrowserPreferencesBroadcast.didChangeHomeButtonDestinationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let rawDest = notification.userInfo?[BrowserPreferencesBroadcast.homeButtonDestinationUserInfoKey] as? String
            let customURL = notification.userInfo?[BrowserPreferencesBroadcast.homeButtonCustomURLUserInfoKey] as? String
            MainActor.assumeIsolated {
                guard let self else { return }
                if let rawDest, let dest = HomeButtonDestination(rawValue: rawDest) {
                    self.homeButtonDestination = dest
                }
                if let customURL {
                    self.homeButtonCustomURL = customURL
                }
            }
        }
        observerBox.add(homeDestinationToken)

        let toolbarButtonsVisibilityToken = notificationCenter.addObserver(
            forName: BrowserPreferencesBroadcast.didChangeToolbarButtonsVisibilityNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let showAi = notification.userInfo?[BrowserPreferencesBroadcast.showAiToolboxButtonUserInfoKey] as? Bool
            let showRecorder = notification.userInfo?[BrowserPreferencesBroadcast.showWorkflowRecorderButtonUserInfoKey] as? Bool
            MainActor.assumeIsolated {
                guard let self else { return }
                if let showAi {
                    self.applyToolbarAiToolboxVisibility(showAi, persistAndBroadcast: false)
                }
                if let showRecorder {
                    self.applyToolbarWorkflowRecorderVisibility(showRecorder, persistAndBroadcast: false)
                }
            }
        }
        observerBox.add(toolbarButtonsVisibilityToken)

        let verticalTabsToken = notificationCenter.addObserver(
            forName: BrowserPreferencesBroadcast.didChangeVerticalTabsNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let enabled = notification.userInfo?[BrowserPreferencesBroadcast.useVerticalTabsUserInfoKey] as? Bool
            MainActor.assumeIsolated {
                guard let self, let enabled else { return }
                self.setUseVerticalTabs(enabled, persistAndBroadcast: false)
            }
        }
        observerBox.add(verticalTabsToken)

        let sidePanelPrefsToken = notificationCenter.addObserver(
            forName: BrowserPreferencesBroadcast.didChangeSidePanelPreferencesNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let rawBehavior = notification.userInfo?[BrowserPreferencesBroadcast.sidePanelDisplayBehaviorUserInfoKey] as? String
            let rawPosition = notification.userInfo?[BrowserPreferencesBroadcast.sidePanelPositionUserInfoKey] as? String
            MainActor.assumeIsolated {
                guard let self else { return }
                if let rawPosition, let position = SidePanelPosition(rawValue: rawPosition) {
                    self.applySidePanelPosition(position)
                }
                if let rawBehavior, let behavior = SidePanelDisplayBehavior(rawValue: rawBehavior) {
                    switch behavior {
                    case .never:
                        _ = self.sidePanelController.setFeatureEnabled(false, animated: true)
                    case .always:
                        if !self.sidePanelController.isVisible {
                            _ = self.sidePanelController.setFeatureEnabled(true, openLayoutMode: .railOnly, animated: true)
                        }
                    case .onHover:
                        if !self.sidePanelController.isFeatureEnabled {
                            _ = self.sidePanelController.setFeatureEnabled(true, openLayoutMode: .disabled, animated: false)
                        }
                    }
                }
            }
        }
        observerBox.add(sidePanelPrefsToken)

        let searchEnginesToken = notificationCenter.addObserver(
            forName: BrowserPreferencesBroadcast.didChangeSearchEnginesNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let defaultRaw = notification.userInfo?[BrowserPreferencesBroadcast.defaultExtendedSearchEngineUserInfoKey] as? String
            let privateRaw = notification.userInfo?[BrowserPreferencesBroadcast.privateExtendedSearchEngineUserInfoKey] as? String
            MainActor.assumeIsolated {
                guard let self else { return }
                let chosenRaw = self.isIncognito ? privateRaw : defaultRaw
                guard let chosenRaw, let extended = ExtendedSearchEngine(rawValue: chosenRaw) else { return }
                self.tabManager.defaultExtendedSearchEngine = extended
                if self.tabManager.activeTab?.isNewTabPage == true {
                    self.syncActiveTabInternalPage()
                }
            }
        }
        observerBox.add(searchEnginesToken)

        let profileChangeToken = notificationCenter.addObserver(
            forName: BrowserProfileBroadcast.didChangeActiveProfileNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let profileID = notification.userInfo?[BrowserProfileBroadcast.profileIDUserInfoKey] as? String
            MainActor.assumeIsolated {
                guard let self, !self.isIncognito else { return }
                if let profileID, let profile = self.profileManager.profile(withID: profileID) {
                    self.switchActiveProfile(profile)
                }
            }
        }
        observerBox.add(profileChangeToken)

        let profilesUpdatedToken = notificationCenter.addObserver(
            forName: BrowserProfileBroadcast.didUpdateProfilesNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, !self.isIncognito else { return }
                let updated = self.profileManager.profile(withID: self.activeProfile.id)
                    ?? self.profileManager.activeProfile
                self.activeProfile = updated
                self.toolbarView.updateProfileDisplay(
                    name: updated.name,
                    initial: updated.badgeInitial,
                    accentColorHex: updated.avatarColorHex,
                    isGuest: updated.isGuest
                )
                self._settingsViewModel?.syncActiveProfileAppearance(
                    name: updated.name,
                    accentColorHex: updated.avatarColorHex
                )
            }
        }
        observerBox.add(profilesUpdatedToken)

        let cwsDetectedToken = notificationCenter.addObserver(
            forName: .prismChromeWebStorePageDetected,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                let storePage = self.extensionManager.detectedStorePage
                self.updateToolbarExtensionStoreIndicator(for: storePage)
                self.syncChromeWebStoreUIForOpenTabs()
            }
        }
        observerBox.add(cwsDetectedToken)

        let extensionsChangedToken = notificationCenter.addObserver(
            forName: .prismExtensionsDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.toolbarView.updatePinnedExtensions(self.extensionManager.pinnedExtensions)
                self.updateToolbarExtensionStoreIndicator(for: self.extensionManager.detectedStorePage)
                self.syncChromeWebStoreUIForOpenTabs()
                _ = self.languageDownloadAutofillApplier.refreshAutofillPreferences()
                guard let activeTab = self.tabManager.activeTab,
                      let handle = activeTab.cefHost,
                      !activeTab.isInternalPage,
                      ChromeExtensionManager.detectChromeWebStorePage(url: activeTab.url, title: activeTab.title) == nil
                else {
                    return
                }
                _ = self.extensionManager.applyMatchingContentScripts(to: handle, pageURL: activeTab.url)
            }
        }
        observerBox.add(extensionsChangedToken)
    }

    private func subscribeToDownloadUpdates() {
        downloadsCancellable = downloadManager.$downloads
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self, self.tabManager.activeTab?.isDownloadsPage == true else { return }
                self.syncActiveTabInternalPage()
            }
    }

    private func subscribeToRemoteMcpTunnelUpdates() {
        let controller = RemoteMcpTunnelController.shared
        remoteMcpTunnelCancellable = controller.$isRunning
            .combineLatest(controller.$status, controller.$activeRemoteClientCount)
            .receive(on: RunLoop.main)
            .sink { [weak self] isRunning, status, clientCount in
                if isRunning {
                    _ = OraMcpClientManager.shared.syncBuiltInFromRunningLocalServerIfAvailable()
                }
                self?.toolbarView.setRemoteMcpTunnelStatus(
                    isActive: isRunning,
                    clientCount: clientCount,
                    publicHost: status?.publicHostname
                )
                self?.syncSidePanelMcpBridgeIndicator()
            }

        localMcpStatusCancellable = LocalMcpServerController.shared.$isRunning
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.syncSidePanelMcpBridgeIndicator()
            }
        syncSidePanelMcpBridgeIndicator()
    }

    private func syncSidePanelMcpBridgeIndicator() {
        let isLocalReady = LocalMcpServerController.shared.isRunning
            || OraMcpClientManager.shared.isBuiltInPrismBrowserMcpConnected
        let isRemoteActive = RemoteMcpTunnelController.shared.isRunning
        sidePanelController.updateMcpBridgeStatus(
            isMcpReady: isLocalReady || isRemoteActive,
            isBridgeActive: sidePanelMcpBridge.isAutoBridgeEnabled,
            isRemoteActive: isRemoteActive
        )
    }

    /// Starts the local loopback `prism-mcp-server` (with live Session Bridge) if not already running
    /// and synchronizes its tools immediately into `OraMcpClientManager.shared` for Ora AI and Side Panel Web LLMs.
    @discardableResult
    public func enableLocalBrowserMcpForSidebar() async -> Bool {
        let local = LocalMcpServerController.shared
        local.refreshProcessState()
        if !local.isRunning {
            let dataDir = (coreService.dataDirectoryPath == ":memory:" || coreService.dataDirectoryPath.isEmpty)
                ? nil
                : coreService.dataDirectoryPath
            do {
                _ = try await local.startHttpServer(
                    port: 0,
                    dataDir: dataDir,
                    zeroAiConfigPath: coreService.zeroAiConfigPath,
                    enableExtensions: true,
                    autoStartSessionBridge: true
                )
            } catch {
                return false
            }
        }
        let synced = OraMcpClientManager.shared.syncBuiltInFromRunningLocalServerIfAvailable()
        if synced {
            _ = try? await OraMcpClientManager.shared.testConnectionAndSyncTools(
                serverID: OraMcpClientManager.builtInPrismBrowserServerID
            )
        }
        syncSidePanelMcpBridgeIndicator()
        return synced
    }

    /// Toggles the native Side Panel Web-LLM <-> MCP Bridge popover anchored to the 44px rail button.
    public func toggleSidePanelMcpBridgePopover(relativeTo anchorView: NSView? = nil) {
        let targetAnchor = anchorView ?? sidePanelController.railView.mcpBridgeAnchorView
        guard targetAnchor.window != nil else { return }
        releaseAllCefFocus()
        _ = OraMcpClientManager.shared.syncBuiltInFromRunningLocalServerIfAvailable()
        sidePanelMcpBridgePopoverController.toggle(
            relativeTo: targetAnchor,
            bridge: sidePanelMcpBridge,
            onEnableLocalMcp: { [weak self] in
                _ = await self?.enableLocalBrowserMcpForSidebar()
            },
            onOpenMcpSettings: { [weak self] in
                self?.sidePanelMcpBridgePopoverController.close()
                _ = self?.openSettingsInTab(selecting: .localMcp)
            }
        )
    }

    /// Lazily creates and mounts the dedicated Multi-AI Tab Relay view inside the Side Panel's independent slot (Option B).
    @discardableResult
    public func ensureMultiAiRelaySidebarView() -> MultiAiRelayHostingView {
        if let existing = multiAiRelaySidebarView {
            return existing
        }
        let transport = LiveBrowserRelayTransport(bridgeProvider: { [weak self] in
            self?.dualTargetCdpBridge
        })
        let created = MultiAiRelayHostingView(
            engine: multiAiRelayEngine,
            transport: transport,
            onSendSummaryToOra: { [weak self] transcriptMarkdown in
                guard let self else { return }
                self.sidePanelController.showOraAIPanel(animated: true)
                let oraView = self.ensureOraAISidebarView()
                self.sidePanelController.setCustomPanelView(oraView)
                let summaryPrompt = "請統整以下多 AI 跨分頁互聊紀錄的核心共識、分歧點與可執行結論：\n\n" + transcriptMarkdown
                oraView.viewModel.activeConversation.messages.append(
                    OraAIMessage(role: .user, content: summaryPrompt)
                )
                oraView.viewModel.activeConversation.updatedAt = Date()
                oraView.viewModel.configStore.upsertConversation(oraView.viewModel.activeConversation)
                oraView.notifyActiveTabChanged()
            }
        )
        multiAiRelaySidebarView = created
        sidePanelController.setRelayPanelView(created)
        return created
    }

    private func bindSettingsViewModelCallbacks(_ vm: SettingsViewModel) {
        if !isIncognito || vm.onPerformClearBrowsingData == nil {
            vm.onPerformClearBrowsingData = { [weak self] options in
                guard let self else {
                    return ClearBrowsingDataOutcome(
                        clearedHistoryCount: 0,
                        clearedCookies: false,
                        clearedCache: false
                    )
                }
                return self.performClearBrowsingData(options)
            }
        }
        if !isIncognito || vm.onOpenDownloadsPage == nil {
            vm.onOpenDownloadsPage = { [weak self] in
                self?.prismOpenDownloadsPage(nil)
            }
        }
        if !isIncognito || vm.onOpenChromeWebStore == nil {
            vm.onOpenChromeWebStore = { [weak self] in
                self?.prismOpenExtensionStore(nil)
            }
        }
        if !isIncognito || vm.onOpenExtensionURL == nil {
            vm.onOpenExtensionURL = { [weak self] url in
                self?.tabManager.createTab(url: url, select: true)
            }
        }
        if !isIncognito || vm.onManageProfiles == nil {
            vm.onManageProfiles = { [weak self] in
                self?.prismOpenProfiles(nil)
            }
        }
        if !isIncognito || vm.onCreateProfile == nil {
            vm.onCreateProfile = { [weak self] in
                guard let self else { return }
                self.toggleProfileSwitcherPopover(relativeTo: self.toolbarView.profileAnchorView)
            }
        }
        if !isIncognito || vm.onClearDownloadHistory == nil {
            vm.onClearDownloadHistory = { [weak self] in
                self?.downloadManager.clearCompletedDownloads()
            }
        }
        if !isIncognito {
            vm.syncActiveProfileAppearance(
                name: activeProfile.name,
                accentColorHex: activeProfile.avatarColorHex
            )
            vm.onUpdateActiveProfileAppearance = { [weak self] newName, newColorHex in
                guard let self, !self.isIncognito else { return }
                let updated = try? self.profileManager.updateProfile(
                    id: self.activeProfile.id,
                    name: newName,
                    avatarColorHex: newColorHex
                )
                if let updated {
                    self.activeProfile = updated
                    self.toolbarView.updateProfileDisplay(
                        name: updated.name,
                        initial: updated.badgeInitial,
                        accentColorHex: updated.avatarColorHex,
                        isGuest: updated.isGuest
                    )
                }
            }
        }
    }

    /// Lazily creates and mounts the native Ora AI sidebar view into `sidePanelController`.
    @discardableResult
    public func ensureOraAISidebarView() -> OraAISidebarHostingView {
        if let existing = oraAISidebarView {
            return existing
        }

        let configStore = self.oraAIConfigStore

        let created = OraAISidebarHostingView.makeSidebarView(
            configStore: configStore,
            mcpManager: .shared,
            coreService: coreService,
            topBannerView: AnyView(
                OraAIMemoryBannerSlotView(
                    model: oraAIMemoryBannerModel,
                    onOpenURL: { [weak self] url in
                        self?.tabManager.createTab(url: url, select: true)
                    }
                )
            ),
            onRequestPageContext: { [weak self] in
                guard let self, let tab = self.tabManager.activeTab else { return nil }
                guard !tab.isInternalPage else { return nil }
                let trimmedURL = tab.url.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmedURL.isEmpty,
                      trimmedURL.caseInsensitiveCompare(AddressBarInputResolver.blankURL) != .orderedSame
                else {
                    return nil
                }
                let enforceZeroAI = configStore.settings.respectZeroAIDomains
                let activePolicy = self.coreService.getSecurityPolicy()
                if (enforceZeroAI || activePolicy.zeroAiDomainsEnabled)
                    && OraAIZeroAIDomainGuard().isBlocked(
                        url: trimmedURL,
                        policy: activePolicy
                    )
                {
                    return nil
                }
                do {
                    let response = try await self.dualTargetCdpBridge.readPageAsync(
                        targetID: DualTargetConstants.activeTabTargetID,
                        mode: .reader,
                        maxTokens: 4096
                    )
                    return OraAIPageContext(
                        url: trimmedURL,
                        title: tab.title,
                        markdownExcerpt: response.content
                    )
                } catch let prismError as PrismError {
                    if case .ZeroAiDomain = prismError {
                        return nil
                    }
                    return OraAIPageContext(url: trimmedURL, title: tab.title, markdownExcerpt: tab.title)
                } catch {
                    return OraAIPageContext(url: trimmedURL, title: tab.title, markdownExcerpt: tab.title)
                }
            },
            onOpenSettings: { [weak self] provider in
                guard let self else { return }
                let targetTab: SettingsTab = (provider == nil) ? .oraAI : .aiEngines
                _ = self.openSettingsInTab(selecting: targetTab)
            },
            onRequestEnableBrowserMcp: { [weak self] in
                guard let self else { return false }
                return await self.enableLocalBrowserMcpForSidebar()
            }
        )
        oraAISidebarView = created
        sidePanelController.setCustomPanelView(created)
        return created
    }

    /// Switches this non-incognito window to `profile`, immediately updating its `BookmarkHistoryStore`,
    /// Bookmarks Bar, toolbar avatar initial/color, and active internal pages.
    public func switchActiveProfile(_ profile: BrowserProfile) {
        guard !isIncognito else { return }
        activeProfile = profile
        toolbarView.updateProfileDisplay(
            name: profile.name,
            initial: profile.badgeInitial,
            accentColorHex: profile.avatarColorHex,
            isGuest: profile.isGuest
        )
        _settingsViewModel?.syncActiveProfileAppearance(
            name: profile.name,
            accentColorHex: profile.avatarColorHex
        )
        if coreService.dataDirectoryPath != ":memory:" && !coreService.dataDirectoryPath.isEmpty {
            bookmarkHistoryStore = profileManager.bookmarkHistoryStore(for: profile)
        }
        bookmarksBarView.refresh(from: bookmarkHistoryStore)
        syncToolbarWithActiveTab()
        if let activeTab = tabManager.activeTab,
           activeTab.isNewTabPage || activeTab.isHistoryPage || activeTab.isBookmarksPage
        {
            syncActiveTabInternalPage()
        }
        refreshOverflowMenuStateIfShown()
    }

    /// Applies default and minimum webpage font sizes (in CSS pt/px) to active and future CEF contexts.
    public func applyFontSizes(defaultFontSizePt: Int, minimumFontSizePt: Int) {
        let clampedDefault = max(9, min(72, defaultFontSizePt))
        let clampedMin = max(0, min(36, minimumFontSizePt))
        self.defaultFontSizePt = clampedDefault
        self.minimumFontSizePt = clampedMin
        prism_cef_runtime_set_font_sizes(Int32(clampedDefault), Int32(clampedMin))
    }

    /// Converts a percentage (`25...500`) to Chromium/CEF zoom level and applies it across live
    /// `http(s)` tabs while leaving `chrome-extension://` and internal pages at their native 100% zoom.
    public func applyDefaultPageZoomPercent(_ zoomPercent: Int) {
        let clampedPercent = max(25, min(500, zoomPercent))
        defaultPageZoomPercent = clampedPercent
        let cefLevel = log(Double(clampedPercent) / 100.0) / log(1.2)
        for tab in tabManager.tabs where !tab.isInternalPage && Self.isWebpageURL(tab.url) {
            _ = tab.setZoomLevel(cefLevel)
        }
        refreshOverflowMenuStateIfShown()
    }

    /// Docks the Side Panel Rail on either the `.right` (default) or `.left` edge of `WebContentContainerView`.
    public func applySidePanelPosition(_ position: SidePanelPosition) {
        sidePanelPosition = position
        sidePanelController.setPosition(position)
        webContentContainer.setSidePanelPosition(position)
    }

    /// Releases Live CEF keyboard and macOS Text Services Manager (IME) focus from both the active
    /// main tab and any live Side Panel WebContents without deactivating Chromium's `BrowserList`
    /// (`release_to_native_chrome = true`), keeping extension `chrome.tabs.query` and Bitwarden overlays intact.
    public func releaseAllCefFocus() {
        webContentContainer.unfocusActiveTabView()
        if let sidePanelCef = sidePanelController.cefHostHandle {
            prism_cef_host_set_focus_ex(sidePanelCef, false, true)
        }
    }

    private func configureBookmarksBarCallbacks() {
        bookmarksBarView.onOpenURLInNewTab = { [weak self] url in
            self?.tabManager.createTab(url: url, select: true)
        }
        bookmarksBarView.onOpenURLInNewWindow = { [weak self] url in
            guard let self else { return }
            if let windowManager = self.delegate as? WindowManager {
                _ = windowManager.openNewWindow(initialURL: url, show: true)
            } else {
                self.delegate?.browserWindowControllerDidRequestNewWindow(self)
            }
        }
        bookmarksBarView.onOpenURLInSidePanel = { [weak self] url in
            guard let self else { return }
            self.sidePanelController.showWebPanel(animated: true)
            _ = try? self.sidePanelController.open(url: url, layoutMode: .expanded, animated: true)
            self.toolbarView.setSidePanelActive(self.sidePanelController.isVisible)
            self.webContentContainer.notifySidePanelLayoutDidChange()
        }
        bookmarksBarView.onOpenURLInIncognitoWindow = { [weak self] url in
            guard let self else { return }
            if let windowManager = self.delegate as? WindowManager {
                _ = windowManager.openNewIncognitoWindow(initialURL: url, show: true)
            } else {
                self.delegate?.browserWindowControllerDidRequestNewIncognitoWindow(self)
            }
        }
        bookmarksBarView.onOpenBookmarkManager = { [weak self] in
            self?.prismOpenBookmarksManager(nil)
        }
        bookmarksBarView.onChangeBookmarksBarMode = { [weak self] mode in
            guard let self else { return }
            self.bookmarksBarDisplayMode = mode
            self.preferencesStore?.set(mode.rawValue, forKey: Self.bookmarksBarDisplayModeDefaultsKey)
            self.preferencesStore?.set(mode != .never, forKey: Self.bookmarksBarVisibleDefaultsKey)
            self._settingsViewModel?.bookmarksBarDisplayMode = mode
            self.applyEffectiveBookmarksBarVisibility(animated: true)
            BraveAppearanceBroadcast.postBookmarksBarDisplayModeChanged(mode, center: self.notificationCenter)
            self.refreshOverflowMenuStateIfShown()
        }
        bookmarksBarView.onToggleAllBookmarksButton = { [weak self] visible in
            guard let self else { return }
            self.showAllBookmarksButton = visible
            BrowserPreferencesStore(userDefaults: self.preferencesStore).saveShowAllBookmarksButton(visible)
            self.bookmarksBarView.setAllBookmarksButtonVisible(visible)
            BrowserPreferencesBroadcast.postShowAllBookmarksButtonChanged(visible, center: self.notificationCenter)
        }
        bookmarksBarView.currentBookmarksBarModeProvider = { [weak self] in
            self?.bookmarksBarDisplayMode ?? .always
        }
        bookmarksBarView.isAllBookmarksButtonVisibleProvider = { [weak self] in
            self?.showAllBookmarksButton ?? true
        }
        bookmarksBarView.onBookmarksDidMutate = { [weak self] in
            guard let self else { return }
            self.syncToolbarWithActiveTab()
            if let activeTab = self.tabManager.activeTab,
               activeTab.isNewTabPage || activeTab.isHistoryPage || activeTab.isBookmarksPage
            {
                self.syncActiveTabInternalPage()
            }
            self.refreshOverflowMenuStateIfShown()
        }
    }

    private func configureExtensionPopupControllerCallbacks() {
        extensionPopupController.onWillPresent = { [weak self] in
            self?.releaseAllCefFocus()
        }
        extensionPopupController.onDidClose = { [weak self] in
            guard let self,
                  let hostWin = self.window,
                  hostWin.isVisible,
                  !self.webContentContainer.isShowingInternalPage
            else {
                return
            }
            // Restore active tab focus & Chromium `BrowserList::GetLastActive()` when the
            // extension popup closes (unless focus moved to another top-level window or a
            // native text input field such as the address bar).
            let keyWin = NSApp?.keyWindow
            let otherTopLevelIsKey = keyWin != nil
                && keyWin !== hostWin
                && keyWin?.parent !== hostWin
            let nativeEditorActive = (keyWin === hostWin) && (hostWin.firstResponder is NSTextView)
            if !otherTopLevelIsKey && !nativeEditorActive {
                self.webContentContainer.focusActiveTabView()
            }
        }
        extensionPopupController.onOpenInNewTab = { [weak self] url in
            self?.tabManager.createTab(url: url, select: true)
        }
        extensionPopupController.onOpenExtensionsSettings = { [weak self] in
            self?.prismOpenExtensionsSettings(nil)
        }
    }

    private func makeExtensionToolbarActions() -> ChromeExtensionToolbarActions {
        ChromeExtensionToolbarActions(
            onOpenURL: { [weak self] url in
                self?.tabManager.createTab(url: url, select: true)
            },
            onOpenExtensionPopup: { [weak self] record in
                guard let self else { return }
                let anchor = self.toolbarView.pinnedExtensionAnchorView(forID: record.id)
                    ?? self.toolbarView.extensionsAnchorView
                self.presentExtensionPopup(for: record, anchorView: anchor)
            },
            onOpenExtensionOptions: { [weak self] record in
                guard let self else { return }
                if let extURL = record.chromeExtensionURLString(relativePath: record.optionsPage) {
                    self.tabManager.createTab(url: extURL, select: true)
                } else if let optionsFileURL = record.optionsFileURL {
                    NSWorkspace.shared.open(optionsFileURL)
                }
            },
            onOpenExtensionsSettings: { [weak self] in
                self?.prismOpenExtensionsSettings(nil)
            },
            onExtensionActivated: { [weak self] _ in
                guard let self else { return }
                self.toolbarView.updatePinnedExtensions(self.extensionManager.pinnedExtensions)
                guard let tab = self.tabManager.activeTab,
                      let handle = tab.cefHost,
                      !tab.isInternalPage
                else {
                    return
                }
                _ = self.extensionManager.applyMatchingContentScripts(to: handle, pageURL: tab.url)
            },
            onRequestRelaunch: { [weak self] in
                self?.notificationCenter.post(name: .prismRequestAppRelaunch, object: nil)
                if self?.notificationCenter !== NotificationCenter.default {
                    NotificationCenter.default.post(name: .prismRequestAppRelaunch, object: nil)
                }
            }
        )
    }

    /// Presents the Brave-style Extensions floating card anchored flush beneath `anchorView`.
    public func presentExtensionsPopover(relativeTo anchorView: NSView? = nil) {
        extensionPopupController.close()
        releaseAllCefFocus()
        let targetAnchor = anchorView ?? toolbarView.extensionsAnchorView
        guard targetAnchor.window != nil else { return }
        let activeTab = tabManager.activeTab
        extensionPopoverController.present(
            relativeTo: targetAnchor,
            currentPageURL: activeTab?.url,
            currentPageTitle: activeTab?.title,
            actions: makeExtensionToolbarActions()
        )
    }

    /// Toggles the Chrome Extensions toolbar floating card anchored to `anchorView`.
    public func toggleExtensionsPopover(relativeTo anchorView: NSView? = nil) {
        if extensionPopoverController.isShown {
            extensionPopoverController.close()
            return
        }
        presentExtensionsPopover(relativeTo: anchorView)
    }

    /// Presents a native borderless extension popup panel directly beneath `anchorView`.
    public func presentExtensionPopup(
        for record: ChromeExtensionRecord,
        anchorView: NSView? = nil
    ) {
        extensionPopoverController.close()
        releaseAllCefFocus()
        let targetAnchor = anchorView
            ?? toolbarView.pinnedExtensionAnchorView(forID: record.id)
            ?? toolbarView.extensionsAnchorView
        guard targetAnchor.window != nil else { return }
        extensionPopupController.present(for: record, relativeTo: targetAnchor)
    }

    /// Toggles a native borderless extension popup panel directly beneath `anchorView`.
    public func toggleExtensionPopup(
        for record: ChromeExtensionRecord,
        anchorView: NSView? = nil
    ) {
        if extensionPopupController.isShown, extensionPopupController.activeExtensionID == record.id {
            extensionPopupController.close()
            return
        }
        presentExtensionPopup(for: record, anchorView: anchorView)
    }

    /// Toggles the Brave-style multi-profile switcher popover anchored to `anchorView`.
    public func toggleProfileSwitcherPopover(relativeTo anchorView: NSView? = nil) {
        if profilePopoverController.isShown {
            profilePopoverController.close()
            return
        }
        releaseAllCefFocus()
        let targetAnchor = anchorView ?? toolbarView.profileAnchorView
        guard targetAnchor.window != nil else { return }
        profilePopoverController.present(
            relativeTo: targetAnchor.bounds,
            of: targetAnchor,
            preferredEdge: .minY,
            manager: profileManager,
            actions: ProfileSwitcherActions(
                onDidSwitchProfile: { [weak self] profile in
                    self?.switchActiveProfile(profile)
                },
                onDidCreateProfile: { [weak self] profile in
                    self?.switchActiveProfile(profile)
                },
                onDidOpenGuestProfile: { [weak self] _ in
                    self?.prismNewIncognitoWindow(nil)
                },
                onDidRequestManageProfiles: { [weak self] in
                    self?.prismOpenProfiles(nil)
                }
            )
        )
    }

    /// Executes real local history clearing and CEF cookie/cache clearing, preserving bookmarks intact.
    @discardableResult
    public func performClearBrowsingData(_ options: ClearBrowsingDataOptions) -> ClearBrowsingDataOutcome {
        var clearedHistoryCount = 0
        if options.clearHistory {
            let cutoff: Date? = options.timeRangeHours.map { hours in
                Date().addingTimeInterval(-TimeInterval(max(1, hours)) * 3600)
            }
            clearedHistoryCount = (try? bookmarkHistoryStore.clearHistory(since: cutoff)) ?? 0
            if !isIncognito {
                if let cutoff {
                    _ = browsingMemoryStore.deleteMemories(since: cutoff)
                } else {
                    _ = browsingMemoryStore.clearAllMemories()
                }
                refreshActiveTabMemoryHints()
            }
            if let cutoff {
                sessionHistoryEntries.removeAll { entry in
                    guard let visitedAt = entry.lastVisitedAt else { return true }
                    return visitedAt >= cutoff
                }
            } else {
                sessionHistoryEntries.removeAll()
            }
            BookmarkHistoryBroadcast.postDidChange(center: notificationCenter)
            if tabManager.activeTab?.isHistoryPage == true {
                syncActiveTabInternalPage()
            }
        }

        if options.clearCookies || options.clearCache {
            let cutoffDate = PrivacyAndClearDataApplier.computeCutoffDate(timeRangeHours: options.timeRangeHours)
            let sinceMs: Int64 = cutoffDate.map { Int64($0.timeIntervalSince1970 * 1000.0) } ?? 0
            prism_cef_runtime_clear_browsing_data_since(options.clearCookies, options.clearCache, sinceMs)
        }

        refreshOverflowMenuStateIfShown()
        return ClearBrowsingDataOutcome(
            clearedHistoryCount: clearedHistoryCount,
            clearedCookies: options.clearCookies,
            clearedCache: options.clearCache
        )
    }

    /// Opens or focuses a native in-tab management page (`prism://history`, `prism://bookmarks`, `prism://downloads`).
    @discardableResult
    public func openOrFocusInternalPage(url: String) -> TabItem {
        if let existing = tabManager.tabs.first(where: { $0.url.caseInsensitiveCompare(url) == .orderedSame }) {
            _ = tabManager.selectTab(id: existing.id)
            syncActiveTabInternalPage()
            applyEffectiveBookmarksBarVisibility(animated: false)
            syncToolbarWithActiveTab()
            return existing
        }
        let created = tabManager.createTab(url: url, select: true)
        syncActiveTabInternalPage()
        applyEffectiveBookmarksBarVisibility(animated: false)
        syncToolbarWithActiveTab()
        return created
    }

    /// Opens or focuses Brave-style in-tab Settings (`prism://settings/...`) inside this browser window.
    @discardableResult
    public func openSettingsInTab(
        selecting tab: SettingsTab? = nil,
        autofillSubpage: AutofillSubpage? = nil
    ) -> TabItem {
        let targetSection = tab ?? .appearance
        let vm = settingsViewModel
        vm.refreshKeychainStatuses()
        vm.refreshSecurityPolicy()
        vm.refreshInstalledChromeExtensions()
        vm.selectedTab = targetSection
        let resolvedSubpage: AutofillSubpage? = (targetSection == .autofill)
            ? (autofillSubpage ?? .overview)
            : nil
        if let resolvedSubpage {
            vm.autofillSubpage = resolvedSubpage
        }
        vm.clearSearch()

        let settingsTab = tabManager.openOrFocusSettingsTab(
            section: targetSection,
            autofillSubpage: resolvedSubpage
        )
        syncActiveTabInternalPage()
        applyEffectiveBookmarksBarVisibility(animated: false)
        syncToolbarWithActiveTab()
        return settingsTab
    }

    /// Toggles the pure native SwiftUI Tab Search popover anchored beneath the trailing `⌄` button.
    public func toggleTabSearchPopover(relativeTo anchorView: NSView? = nil) {
        if let existing = tabSearchPopover, existing.isShown {
            existing.performClose(nil)
            return
        }

        releaseAllCefFocus()

        let selectedID = tabManager.selectedTabID
        let items = tabManager.tabs.map { tab in
            TabSearchItem(
                id: tab.id,
                title: tab.title,
                url: tab.url,
                isSelected: tab.id == selectedID,
                isSettingsPage: tab.isSettingsPage,
                isNewTabPage: tab.isNewTabPage
            )
        }

        let popover = NSPopover()
        popover.behavior = .transient
        popover.animates = true
        popover.contentViewController = NSHostingController(
            rootView: TabSearchPopoverView(
                items: items,
                onSelectTab: { [weak self, weak popover] tabID in
                    self?.tabManager.selectTab(id: tabID)
                    popover?.performClose(nil)
                },
                onCloseTab: { [weak self] tabID in
                    self?.tabManager.closeTab(id: tabID)
                }
            )
        )
        tabSearchPopover = popover

        let targetAnchor = anchorView ?? tabStripView.tabSearchAnchorView
        if let anchorWindow = targetAnchor.window {
            notificationCenter.post(name: .prismPopoverWillPresentTextInput, object: anchorWindow)
            popover.show(relativeTo: targetAnchor.bounds, of: targetAnchor, preferredEdge: .minY)
            NativeIMETextField.promotePopoverWindowToKey(popover: popover, anchorWindow: anchorWindow)
        }
    }

    private func syncActiveTabInternalPage() {
        guard let activeTab = tabManager.activeTab else {
            webContentContainer.showInternalPageView(nil)
            return
        }

        if activeTab.isSettingsPage {
            let section = SettingsTab.from(settingsURL: activeTab.url) ?? .appearance
            let vm = settingsViewModel
            if vm.selectedTab != section {
                vm.selectedTab = section
            }
            if section == .autofill,
               let parsedSubpage = SettingsViewModel.autofillSubpage(fromSettingsURL: activeTab.url),
               vm.autofillSubpage != parsedSubpage
            {
                vm.autofillSubpage = parsedSubpage
            }

            let hostingView: NSHostingView<SettingsView>
            if let existing = settingsHostingView {
                hostingView = existing
            } else {
                let slots = PrismSettingsIntegrationSlots.makeSlots(
                    keychainStore: keychainStore,
                    preferencesStore: preferencesStore,
                    profileManager: profileManager,
                    extensionManager: extensionManager,
                    settingsViewModel: vm,
                    onOpenURL: { [weak self] url in
                        self?.tabManager.createTab(url: url, select: true)
                    },
                    onOpenSettingsTab: { [weak self] targetTab in
                        _ = self?.openSettingsInTab(selecting: targetTab)
                    },
                    onSwitchProfile: { [weak self] profile in
                        self?.switchActiveProfile(profile)
                    },
                    onOpenGuestWindow: { [weak self] in
                        self?.prismNewIncognitoWindow(nil)
                    }
                )
                let settingsView = SettingsView(
                    viewModel: vm,
                    onTabSelected: { [weak self] newTab in
                        guard let self,
                              let currentTab = self.tabManager.activeTab,
                              currentTab.isSettingsPage
                        else {
                            return
                        }
                        let desiredSubpage: AutofillSubpage? = (newTab == .autofill)
                            ? self.settingsViewModel.autofillSubpage
                            : nil
                        let desiredURL = desiredSubpage?.settingsURL ?? newTab.settingsURL
                        if currentTab.url != desiredURL {
                            currentTab.updateInternalSettingsRoute(to: newTab, autofillSubpage: desiredSubpage)
                            self.syncToolbarWithActiveTab()
                        }
                    },
                    onAutofillSubpageSelected: { [weak self] newSubpage in
                        guard let self,
                              let currentTab = self.tabManager.activeTab,
                              currentTab.isSettingsPage,
                              self.settingsViewModel.selectedTab == .autofill
                        else {
                            return
                        }
                        if currentTab.url != newSubpage.settingsURL {
                            currentTab.updateInternalSettingsRoute(to: .autofill, autofillSubpage: newSubpage)
                            self.syncToolbarWithActiveTab()
                        }
                    },
                    oraAISettingsContent: slots.oraAI,
                    extensionsSettingsContent: slots.extensions,
                    profilesManagementContent: slots.profiles
                )
                let created = WindowSafeHostingView(rootView: settingsView)
                settingsHostingView = created
                hostingView = created
            }

            webContentContainer.showInternalPageView(hostingView)
            return
        }

        if activeTab.isNewTabPage {
            let recentBookmarks = Array(bookmarkHistoryStore.bookmarksBarSnapshot().bookmarks.prefix(4))
            lastNewTabBlockedCountRendered = tabManager.totalBlockedRequests
            let dashboardView = BraveNewTabView(
                defaultSearchEngine: tabManager.defaultSearchEngine,
                totalBlockedCount: tabManager.totalBlockedRequests,
                recentBookmarks: recentBookmarks,
                showStatsCard: newTabShowStatsCard,
                showQuickAccessCard: newTabShowQuickAccessCard,
                useAuroraBackground: newTabUseAuroraBackground,
                onSubmitSearch: { [weak self] query in
                    self?.tabManager.navigateActiveTab(to: query)
                },
                onOpenURL: { [weak self] url in
                    self?.tabManager.navigateActiveTab(to: url)
                },
                onOpenSettings: { [weak self] in
                    _ = self?.openSettingsInTab(selecting: .appearance)
                },
                onOpenImport: { [weak self] in
                    _ = self?.openSettingsInTab(selecting: .migration)
                }
            )

            let hostingView: NSHostingView<BraveNewTabView>
            if let existing = newTabHostingView {
                existing.rootView = dashboardView
                hostingView = existing
            } else {
                let created = WindowSafeHostingView(rootView: dashboardView)
                newTabHostingView = created
                hostingView = created
            }

            webContentContainer.showInternalPageView(hostingView)
            return
        }

        if activeTab.isHistoryPage {
            let historyView = BraveHistoryPageView(
                entries: combinedHistoryEntries(),
                memoryStore: browsingMemoryStore,
                onOpenURL: { [weak self] url in
                    self?.tabManager.navigateActiveTab(to: url)
                },
                onDeleteEntry: { [weak self] entry in
                    guard let self else { return }
                    _ = try? self.bookmarkHistoryStore.removeHistoryEntry(url: entry.url)
                    _ = self.browsingMemoryStore.deleteMemory(url: entry.url)
                    self.sessionHistoryEntries.removeAll {
                        MigrationURLSanitizer.normalizedKey(for: $0.url) == MigrationURLSanitizer.normalizedKey(for: entry.url)
                            || $0.url == entry.url
                    }
                    BookmarkHistoryBroadcast.postDidChange(center: self.notificationCenter)
                    self.syncActiveTabInternalPage()
                },
                onOpenClearBrowsingData: { [weak self] in
                    self?.prismOpenClearBrowsingData(nil)
                },
                onOpenImport: { [weak self] in
                    _ = self?.openSettingsInTab(selecting: .migration)
                },
                onClearMemory: { [weak self] in
                    self?.refreshActiveTabMemoryHints()
                }
            )

            let hostingView: NSHostingView<BraveHistoryPageView>
            if let existing = historyHostingView {
                existing.rootView = historyView
                hostingView = existing
            } else {
                let created = WindowSafeHostingView(rootView: historyView)
                historyHostingView = created
                hostingView = created
            }

            webContentContainer.showInternalPageView(hostingView)
            return
        }

        if activeTab.isBookmarksPage {
            let bookmarksView = BraveBookmarksPageView(
                bookmarks: bookmarkHistoryStore.bookmarksBarSnapshot().bookmarks,
                onOpenURL: { [weak self] url in
                    self?.tabManager.navigateActiveTab(to: url)
                },
                onAddBookmark: { [weak self] title, url, folderPath in
                    guard let self else { return }
                    let entry = ImportedBookmark(
                        url: url,
                        title: title,
                        folderPath: folderPath,
                        sourceBrowser: .chrome,
                        dateAdded: Date()
                    )
                    _ = try? self.bookmarkHistoryStore.merge(bookmarks: [entry], history: [])
                    BookmarkHistoryBroadcast.postDidChange(center: self.notificationCenter)
                    self.syncActiveTabInternalPage()
                },
                onDeleteBookmark: { [weak self] bookmark in
                    guard let self else { return }
                    _ = try? self.bookmarkHistoryStore.removeBookmark(url: bookmark.url)
                    BookmarkHistoryBroadcast.postDidChange(center: self.notificationCenter)
                    self.syncActiveTabInternalPage()
                },
                onOpenImport: { [weak self] in
                    _ = self?.openSettingsInTab(selecting: .migration)
                }
            )

            let hostingView: NSHostingView<BraveBookmarksPageView>
            if let existing = bookmarksHostingView {
                existing.rootView = bookmarksView
                hostingView = existing
            } else {
                let created = WindowSafeHostingView(rootView: bookmarksView)
                bookmarksHostingView = created
                hostingView = created
            }

            webContentContainer.showInternalPageView(hostingView)
            return
        }

        if activeTab.isDownloadsPage {
            let displayItems = downloadManager.downloads.map { record in
                DownloadDisplayItem(
                    id: record.id,
                    fileName: record.fileName,
                    url: record.url,
                    fullPath: record.fullPath,
                    receivedBytes: record.receivedBytes,
                    totalBytes: record.totalBytes,
                    percentComplete: record.percentComplete,
                    isInProgress: record.state == .inProgress,
                    isComplete: record.state == .completed,
                    isCanceled: record.state == .canceled,
                    startedAt: record.startedAt
                )
            }

            let downloadsView = BraveDownloadsPageView(
                items: displayItems,
                downloadsDirectoryPath: downloadManager.downloadDirectoryPath,
                onCancelDownload: { [weak self] downloadID in
                    self?.downloadManager.cancelDownload(id: downloadID)
                },
                onRevealInFinder: { [weak self] fullPath in
                    guard let self else { return }
                    if let record = self.downloadManager.downloads.first(where: { $0.fullPath == fullPath }) {
                        self.downloadManager.revealInFinder(id: record.id)
                    } else if !fullPath.isEmpty, FileManager.default.fileExists(atPath: fullPath) {
                        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: fullPath)])
                    }
                },
                onOpenFile: { [weak self] fullPath in
                    guard let self else { return }
                    if let record = self.downloadManager.downloads.first(where: { $0.fullPath == fullPath }) {
                        self.downloadManager.openDownloadedFile(id: record.id)
                    } else if !fullPath.isEmpty, FileManager.default.fileExists(atPath: fullPath) {
                        NSWorkspace.shared.open(URL(fileURLWithPath: fullPath))
                    }
                },
                onClearCompleted: { [weak self] in
                    self?.downloadManager.clearCompletedDownloads()
                    self?.syncActiveTabInternalPage()
                },
                onOpenDownloadSettings: { [weak self] in
                    _ = self?.openSettingsInTab(selecting: .downloads)
                }
            )

            let hostingView: NSHostingView<BraveDownloadsPageView>
            if let existing = downloadsHostingView {
                existing.rootView = downloadsView
                hostingView = existing
            } else {
                let created = WindowSafeHostingView(rootView: downloadsView)
                downloadsHostingView = created
                hostingView = created
            }

            webContentContainer.showInternalPageView(hostingView)
            return
        }

        if activeTab.isViewSourcePage {
            let targetURL = ViewSourceURLHelper.extractTargetURL(from: activeTab.url)
            let matchingTab: TabItem? = targetURL.flatMap { target in
                tabManager.tabs.first(where: { !$0.isInternalPage && $0.url == target })
            }
            let viewSourceView = ViewSourcePageView(
                sourceURL: activeTab.url,
                sourceTab: matchingTab,
                onOpenOriginalURL: { [weak self] originalURL in
                    self?.tabManager.navigateActiveTab(to: originalURL)
                }
            )
            let hostingView: NSHostingView<ViewSourcePageView>
            if let existing = viewSourceHostingView {
                existing.rootView = viewSourceView
                hostingView = existing
            } else {
                let created = WindowSafeHostingView(rootView: viewSourceView)
                viewSourceHostingView = created
                hostingView = created
            }
            webContentContainer.showInternalPageView(hostingView)
            return
        }

        let wasShowingInternal = webContentContainer.isShowingInternalPage
        webContentContainer.showInternalPageView(nil)
        if wasShowingInternal {
            webContentContainer.focusActiveTabView()
        }
    }

    private func effectiveBookmarksBarVisible(for tab: TabItem?) -> Bool {
        switch bookmarksBarDisplayMode {
        case .always:
            return true
        case .newTabOnly:
            return tab?.isNewTabPage == true
        case .never:
            return false
        }
    }

    private func applyEffectiveBookmarksBarVisibility(animated: Bool) {
        let shouldShow = effectiveBookmarksBarVisible(for: tabManager.activeTab)
        if shouldShow {
            bookmarksBarView.refreshIfNeeded(from: bookmarkHistoryStore)
        }
        guard bookmarksBarView.isBarVisible != shouldShow else { return }
        bookmarksBarView.setBarVisible(shouldShow, animated: animated)
        window?.contentView?.layoutSubtreeIfNeeded()
        webContentContainer.syncActiveTabSizeIfNeeded(force: true)
    }

    private func isURLBookmarked(_ rawURL: String) -> Bool {
        bookmarkHistoryStore.containsBookmark(url: rawURL)
    }

    /// Synchronizes the orange-red `GUARD RELAXED` toolbar badge directly against Rust `PrismCoreService`.
    public func refreshGuardRelaxedBadge(animated: Bool = true) {
        let wasBadgeVisible = toolbarView.isGuardRelaxedBadgeVisible
        let policy = coreService.getSecurityPolicy()
        let relaxed = policy.isGuardRelaxed
        if wasBadgeVisible && !relaxed && policy.zeroAiDomainsEnabled && !oraAIConfigStore.settings.respectZeroAIDomains {
            oraAIConfigStore.setRespectZeroAIDomains(true)
        }
        toolbarView.setGuardRelaxedVisible(relaxed, animated: animated)
    }

    /// Refreshes the Bookmarks Bar from `bookmarkHistoryStore`.
    public func refreshBookmarksBar() {
        try? bookmarkHistoryStore.reloadFromDisk()
        bookmarksBarView.refresh(from: bookmarkHistoryStore)
    }

    /// Immediately aborts any active Live Action loop, workflow replay, Ora AI generation, and Rust agent run (< 100ms hardware Esc takeover).
    @discardableResult
    public func triggerEmergencyAgentCancel() -> HardwareEscTakeoverMetrics {
        let metrics = liveActionCoordinator.triggerHardwareEscTakeover()
        oraAISidebarView?.cancelActiveGeneration()
        actionRecorderEngine.cancelReplay(coreService: coreService)
        multiAiRelayEngine.emergencyStop()
        sidePanelMcpBridge.emergencyStop()
        tabManager.setAiGroupActivelyOperating(false)
        coreService.cancelActiveAgent()
        return metrics
    }

    /// Handles `Esc`: prioritizes dismissing Find Bar when open while ALWAYS guaranteeing `< 100ms`
    /// hardware takeover whenever an AI agent or workflow replay is active.
    @discardableResult
    public func handleEscapeKeyAction() -> HardwareEscTakeoverMetrics? {
        let hasActiveAgent = liveActionCoordinator.isRunning
            || liveActionOverlayView.isOverlayActive
            || actionRecorderEngine.isReplaying
        if findBarView.isFindBarVisible {
            closeFindBar()
            if hasActiveAgent {
                return triggerEmergencyAgentCancel()
            }
            actionRecorderEngine.cancelReplay(coreService: coreService)
            coreService.cancelActiveAgent()
            return nil
        }
        return triggerEmergencyAgentCancel()
    }

    /// Forwards an `NSEvent` key press to the hardware Esc takeover handler.
    @discardableResult
    public func handleKeyEventForAgentTakeover(_ event: NSEvent) -> Bool {
        if event.keyCode == 53 && findBarView.isFindBarVisible {
            _ = handleEscapeKeyAction()
            return true
        }
        return liveActionCoordinator.handleKeyEvent(event)
    }

    /// Propagates HTML5 video (e.g. YouTube player) full-screen transitions to auto-hide the Side Panel Rail.
    public func setVideoFullScreen(_ isFullScreen: Bool, animated: Bool = true) {
        sidePanelController.setVideoFullScreen(isFullScreen, animated: animated)
    }

    /// Sprint 3 clean extension hook for attaching the 44px Native Side Panel Rail.
    public func attachSidePanelSlot(_ provider: SidePanelSlotProviding?) {
        webContentContainer.attachSidePanelSlot(provider)
    }

    /// Attaches the unforgeable native AppKit Red-Action `NSPanel` presenter to this window's
    /// `DualTargetCdpBridge` so MainTab fallback actions and Workflow live replay are protected identically to Rust routes.
    public func setRedActionPresenter(_ presenter: (any RedActionConfirmationPresenting)?) {
        redActionPresenter = presenter
        dualTargetCdpBridge.setRedActionPresenter(presenter)
    }

    /// Creates a `ShieldsPopoverViewModel` bound to the active tab and real SQLite-backed `PrismCoreService`.
    public func makeActiveShieldsPopoverViewModel() -> ShieldsPopoverViewModel {
        let active = tabManager.activeTab
        let origin = active?.currentOrigin ?? AddressBarInputResolver.blankURL
        let blocked = active?.blockedCount ?? 0

        let viewModel = ShieldsPopoverViewModel(
            origin: origin,
            blockedCount: blocked,
            coreService: coreService
        ) { [weak self] updatedOrigin, newMode in
            guard let self else { return }
            self.tabManager.applyShieldModeUpdate(origin: updatedOrigin, mode: newMode)
            self.syncToolbarWithActiveTab()
        }
        return viewModel
    }

    public func toggleShieldsPopover(relativeTo anchorView: NSView? = nil) {
        if let existing = shieldsPopover, existing.isShown {
            existing.performClose(nil)
            return
        }

        let viewModel = makeActiveShieldsPopoverViewModel()
        shieldsPopoverViewModel = viewModel

        let popover = NSPopover()
        popover.behavior = .transient
        popover.animates = true
        popover.contentViewController = NSHostingController(rootView: ShieldsPopoverView(viewModel: viewModel))
        shieldsPopover = popover

        let targetAnchor = anchorView ?? toolbarView.shieldsAnchorView
        if targetAnchor.window != nil {
            popover.show(relativeTo: targetAnchor.bounds, of: targetAnchor, preferredEdge: .minY)
        }
    }

    public func toggleAiResearchPopover(relativeTo anchorView: NSView? = nil) {
        if aiToolboxPanelController.isShown {
            aiToolboxPanelController.close()
            toolbarView.setAiToolboxActive(false)
            return
        }

        guard toolbarView.isAiToolboxButtonVisible else { return }

        let targetAnchor = anchorView ?? toolbarView.aiToolboxAnchorView
        guard targetAnchor.window != nil else { return }

        aiToolboxPanelController.toggle(
            relativeTo: targetAnchor,
            coordinator: intelligenceCoordinator
        )
        toolbarView.setAiToolboxActive(aiToolboxPanelController.isShown)
    }

    /// Builds the pure native AppKit `NSMenu` for legacy toolbar `☰` main menu compatibility tests.
    public func buildToolbarMainMenu() -> NSMenu {
        BrowserMenuBuilder.makeToolbarMainMenu(
            target: self,
            canReopenClosedTab: tabManager.canReopenClosedTab,
            isBookmarksBarVisible: bookmarksBarView.isBarVisible,
            historyEntries: combinedHistoryEntries()
        )
    }

    /// Computes the current live state snapshot rendered by the 1:1 Brave-style `☰` overflow popover.
    public func buildBraveOverflowMenuState() -> BraveOverflowMenuState {
        let sidePanelMode: BraveSidebarMenuMode
        if !sidePanelController.hasLiveWebContents || sidePanelController.layoutMode == .disabled {
            sidePanelMode = .off
        } else if sidePanelController.layoutMode == .collapsedEdge {
            sidePanelMode = .autoHide
        } else {
            sidePanelMode = .on
        }

        return BraveOverflowMenuState(
            sidePanelMode: sidePanelMode,
            zoomPercent: tabManager.activeTabZoomPercent,
            isFullScreen: window?.styleMask.contains(.fullScreen) == true,
            isBookmarksBarVisible: bookmarksBarView.isBarVisible,
            canReopenClosedTab: tabManager.canReopenClosedTab,
            isIncognitoWindow: isIncognito,
            recentlyClosedTabs: tabManager.recentlyClosedTabEntries,
            recentHistory: combinedHistoryEntries(limit: 50),
            recentBookmarks: bookmarkHistoryStore.bookmarksBarSnapshot().bookmarks
        )
    }

    /// Builds the full 35-action table wired to real native AppKit/CEF/Rust handlers for the `☰` popover.
    public func buildBraveOverflowMenuActions() -> BraveOverflowMenuActions {
        BraveOverflowMenuActions(
            onNewTab: { [weak self] in
                self?.prismNewTab(nil)
            },
            onNewWindow: { [weak self] in
                self?.prismNewWindow(nil)
            },
            onNewIncognitoWindow: { [weak self] in
                self?.prismNewIncognitoWindow(nil)
            },
            onSelectSidePanelMode: { [weak self] mode in
                self?.applySidePanelMenuMode(mode)
            },
            onOpenPasswords: { [weak self] in
                _ = self?.openSettingsInTab(selecting: .autofill, autofillSubpage: .passwords)
            },
            onOpenPaymentMethods: { [weak self] in
                _ = self?.openSettingsInTab(selecting: .autofill, autofillSubpage: .payments)
            },
            onOpenAddresses: { [weak self] in
                _ = self?.openSettingsInTab(selecting: .autofill, autofillSubpage: .contactInfo)
            },
            onOpenHistoryPage: { [weak self] in
                self?.prismOpenHistoryPage(nil)
            },
            onReopenClosedTab: { [weak self] in
                self?.prismReopenClosedTab(nil)
            },
            onOpenURL: { [weak self] url in
                self?.tabManager.navigateActiveTab(to: url)
            },
            onToggleBookmarksBar: { [weak self] in
                self?.prismToggleBookmarksBar(nil)
            },
            onOpenBookmarksManager: { [weak self] in
                self?.prismOpenBookmarksManager(nil)
            },
            onBookmarkCurrentPage: { [weak self] in
                self?.prismBookmarkCurrentPage(nil)
            },
            onOpenImportSettings: { [weak self] in
                self?.prismOpenMigrationSettings(nil)
            },
            onOpenDownloadsPage: { [weak self] in
                self?.prismOpenDownloadsPage(nil)
            },
            onOpenExtensionsPage: { [weak self] in
                self?.prismOpenExtensionsSettings(nil)
            },
            onOpenClearBrowsingData: { [weak self] in
                self?.prismOpenClearBrowsingData(nil)
            },
            onZoomOut: { [weak self] in
                self?.prismZoomOut(nil)
                self?.refreshOverflowMenuStateIfShown()
            },
            onZoomIn: { [weak self] in
                self?.prismZoomIn(nil)
                self?.refreshOverflowMenuStateIfShown()
            },
            onResetZoom: { [weak self] in
                self?.prismResetZoom(nil)
                self?.refreshOverflowMenuStateIfShown()
            },
            onToggleFullScreen: { [weak self] in
                self?.prismToggleFullScreen(nil)
            },
            onPrint: { [weak self] in
                self?.prismPrintPage(nil)
            },
            onFindInPage: { [weak self] in
                self?.prismOpenFindBar(nil)
            },
            onCut: {
                _ = NSApp?.sendAction(#selector(NSText.cut(_:)), to: nil, from: nil)
            },
            onCopy: {
                _ = NSApp?.sendAction(#selector(NSText.copy(_:)), to: nil, from: nil)
            },
            onPaste: {
                _ = NSApp?.sendAction(#selector(NSText.paste(_:)), to: nil, from: nil)
            },
            onSavePageAs: { [weak self] in
                self?.prismSavePageAs(nil)
            },
            onCopyCurrentURL: { [weak self] in
                self?.prismCopyCurrentURL(nil)
            },
            onShareCurrentPage: { [weak self] sourceView in
                self?.shareCurrentPage(relativeTo: sourceView)
            },
            onOpenDevTools: { [weak self] in
                self?.prismOpenDevTools(nil)
            },
            onViewPageSource: { [weak self] in
                self?.prismViewPageSource(nil)
            },
            onOpenTaskAndMemorySettings: { [weak self] in
                _ = self?.openSettingsInTab(selecting: .system)
            },
            onOpenAbout: { [weak self] in
                _ = self?.openSettingsInTab(selecting: .system)
            },
            onCheckForUpdates: { [weak self] in
                self?.checkForUpdates(nil)
            },
            onOpenSettings: { [weak self] in
                self?.prismOpenSettings(nil)
            },
            onOpenOraAI: { [weak self] in
                self?.prismOpenOraAI(nil)
            },
            onOpenExtensionStore: { [weak self] in
                self?.prismOpenExtensionStore(nil)
            },
            onOpenProfiles: { [weak self] in
                self?.prismOpenProfiles(nil)
            }
        )
    }

    /// Presents the 1:1 Brave-style `☰` overflow popover anchored to this window's toolbar menu button.
    public func presentBraveOverflowMenuForCurrentWindow() {
        let anchorView = toolbarView.mainMenuAnchorView
        guard anchorView.window != nil else { return }
        overflowMenuController.present(
            relativeTo: anchorView.bounds,
            of: anchorView,
            preferredEdge: .minY,
            state: buildBraveOverflowMenuState(),
            actions: buildBraveOverflowMenuActions()
        )
    }

    /// Pushes updated live browser state into the `☰` overflow popover if it is currently visible.
    public func refreshOverflowMenuStateIfShown() {
        guard overflowMenuController.isShown else { return }
        overflowMenuController.update(state: buildBraveOverflowMenuState())
    }

    /// Applies the three-way Side Panel selector (`開啟` / `自動隱藏` / `關閉`) directly to `SidePanelController`.
    public func applySidePanelMenuMode(_ mode: BraveSidebarMenuMode) {
        switch mode {
        case .on:
            if sidePanelController.hasLiveWebContents {
                _ = sidePanelController.setLayoutMode(.expanded, animated: true)
            } else {
                _ = sidePanelController.setFeatureEnabled(true, openLayoutMode: .expanded, animated: true)
            }
        case .autoHide:
            if sidePanelController.hasLiveWebContents {
                _ = sidePanelController.setLayoutMode(.collapsedEdge, animated: true)
            } else {
                _ = sidePanelController.setFeatureEnabled(true, openLayoutMode: .collapsedEdge, animated: true)
            }
        case .off:
            sidePanelController.close(animated: true)
        }
        toolbarView.setSidePanelActive(sidePanelController.isVisible)
        webContentContainer.notifySidePanelLayoutDidChange()
        refreshOverflowMenuStateIfShown()
    }

    private func shareCurrentPage(relativeTo sourceView: NSView?) {
        guard let activeTab = tabManager.activeTab,
              let url = URL(string: activeTab.url),
              let anchor = sourceView ?? toolbarView.mainMenuAnchorView as NSView?,
              anchor.window != nil
        else {
            return
        }
        let picker = NSSharingServicePicker(items: [url])
        picker.show(relativeTo: anchor.bounds, of: anchor, preferredEdge: .minY)
    }

    private func updateWindowTitle(for tab: TabItem) {
        window?.title = isIncognito ? "\(tab.title)（無痕）" : tab.title
    }

    public func showFindBar() {
        webContentContainer.unfocusActiveTabView()
        findBarView.presentAndFocus()
    }

    public func closeFindBar() {
        findBarView.dismiss()
        tabManager.stopFindingInActiveTab(clearSelection: true)
    }

    private func combinedHistoryEntries(limit: Int? = nil) -> [ImportedHistoryEntry] {
        var seen: Set<String> = []
        var merged: [ImportedHistoryEntry] = []

        for entry in sessionHistoryEntries {
            if seen.insert(entry.url).inserted {
                merged.append(entry)
            }
            if let limit, merged.count >= limit {
                return merged
            }
        }
        let persisted: [ImportedHistoryEntry]
        if let limit {
            persisted = bookmarkHistoryStore.recentHistory(limit: limit)
        } else {
            persisted = bookmarkHistoryStore.snapshot().history.sorted {
                ($0.lastVisitedAt ?? .distantPast) > ($1.lastVisitedAt ?? .distantPast)
            }
        }
        for entry in persisted {
            if seen.insert(entry.url).inserted {
                merged.append(entry)
            }
            if let limit, merged.count >= limit {
                break
            }
        }
        return merged
    }

    private func recordBrowsingVisitIfNeeded(for tab: TabItem) {
        // Incognito windows MUST NEVER persist browsing visits to history or disk.
        guard !isIncognito, !tab.isInternalPage else { return }

        let url = tab.url
        let title = tab.title
        guard let parsed = URL(string: url),
              let scheme = parsed.scheme?.lowercased(),
              (scheme == "http" || scheme == "https"),
              parsed.host != nil
        else {
            return
        }

        let prevSession = lastSessionHistoryKeyByTabID[tab.id]
        if prevSession?.url != url || prevSession?.title != title {
            lastSessionHistoryKeyByTabID[tab.id] = (url: url, title: title)
            recordSessionHistoryVisit(url: url, title: title)
        }

        guard !tab.isLoading else { return }
        let previous = lastPersistedVisitByTabID[tab.id]
        let isNewVisit = (previous == nil)
            || (previous?.url != url)
            || (tab.loadEndCount > (previous?.loadEndCount ?? -1))
        guard isNewVisit else { return }

        lastPersistedVisitByTabID[tab.id] = (url: url, loadEndCount: tab.loadEndCount)
        bookmarkHistoryStore.recordVisitAsync(url: url, title: title)
        indexTabIntoBrowsingMemoryIfNeeded(for: tab)
    }

    private func indexTabIntoBrowsingMemoryIfNeeded(for tab: TabItem) {
        guard !isIncognito, !tab.isInternalPage, !tab.isLoading else { return }
        let url = tab.url
        guard !dualTargetCdpBridge.isZeroAiBlocked(url: url) else { return }

        let previous = lastIndexedMemoryByTabID[tab.id]
        let isNewIndex = (previous == nil)
            || (previous?.url != url)
            || (tab.loadEndCount > (previous?.loadEndCount ?? -1))
        guard isNewIndex else { return }

        lastIndexedMemoryByTabID[tab.id] = (url: url, loadEndCount: tab.loadEndCount)

        let title = tab.title
        let policy = coreService.getSecurityPolicy()
        let store = browsingMemoryStore
        let incognito = isIncognito

        // Keep in-memory test stores synchronous and deterministic; offload persistent SQLite indexing
        // off the main thread so multi-megabyte SQLite WAL writes & link scans never stutter scrolling.
        if store.storageFilePath == ":memory:" {
            let pageContent: String
            if let readResp = try? dualTargetCdpBridge.readPage(
                targetID: tab.targetID,
                mode: .reader,
                deltaSinceRev: nil,
                maxTokens: 1536
            ), !readResp.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                pageContent = readResp.content
            } else {
                pageContent = title
            }
            _ = store.indexVisitedPage(
                url: url,
                title: title,
                content: pageContent,
                isIncognito: incognito,
                securityPolicy: policy
            )
            if tabManager.selectedTabID == tab.id {
                refreshActiveTabMemoryHints()
            }
            return
        }

        let tabID = tab.id
        Task.detached(priority: .utility) { [weak self] in
            _ = store.indexVisitedPage(
                url: url,
                title: title,
                content: title,
                isIncognito: incognito,
                securityPolicy: policy
            )
            await MainActor.run {
                guard let self, self.tabManager.selectedTabID == tabID else { return }
                self.scheduleActiveTabMemoryHintsIfNeeded(force: true)
            }
        }
    }

    private func recordSessionHistoryVisit(url: String, title: String) {
        guard !isIncognito else { return }
        guard let parsed = URL(string: url),
              let scheme = parsed.scheme?.lowercased(),
              (scheme == "http" || scheme == "https"),
              parsed.host != nil
        else {
            return
        }
        sessionHistoryEntries.removeAll { $0.url == url }
        sessionHistoryEntries.insert(
            ImportedHistoryEntry(
                url: url,
                title: title.isEmpty ? AddressBarInputResolver.displayTitle(for: url) : title,
                visitCount: 1,
                lastVisitedAt: Date(),
                sourceBrowser: .chrome
            ),
            at: 0
        )
        if sessionHistoryEntries.count > 40 {
            sessionHistoryEntries.removeLast(sessionHistoryEntries.count - 40)
        }
    }

    /// Decision returned by `evaluateCefFocusReleaseOnHostResignKey` when `hostWindow` resigns key.
    public enum HostResignKeyFocusDecision: Equatable, Sendable {
        case keepFocus
        case deferUntilKeyHandoffSettles
        case releaseImmediately
    }

    /// Determines whether Live CEF focus should be released when `hostWindow` resigns key.
    /// Keeps focus for `hostWindow`, owned child/grandchild windows (CEF `chromeChildWindow`,
    /// Autofill dropdowns, SidePanel, Bitwarden inline overlays), and managed CEF windows;
    /// defers while `NSApp.keyWindow` is transiently `nil` during an active-app handoff so
    /// macOS IME / Caps Lock switches never suffer premature `SetFocus(false)` focus loss.
    public static func evaluateCefFocusReleaseOnHostResignKey(
        hostWindow: NSWindow,
        currentKeyWindow: NSWindow?,
        appIsActive: Bool
    ) -> HostResignKeyFocusDecision {
        guard let keyWin = currentKeyWindow else {
            return appIsActive ? .deferUntilKeyHandoffSettles : .releaseImmediately
        }
        if keyWin === hostWindow {
            return .keepFocus
        }
        if let rawID = keyWin.identifier?.rawValue,
           rawID.hasPrefix("com.projectprism.cef.managed-")
        {
            return .keepFocus
        }
        var ancestor: NSWindow? = keyWin
        var depth = 0
        while let current = ancestor, depth < 8 {
            if current === hostWindow {
                return .keepFocus
            }
            ancestor = current.parent
            depth += 1
        }
        return .releaseImmediately
    }

    private func handleBrowserShortcutEvent(_ event: NSEvent) -> Bool {
        // Mask strictly to shortcut modifiers so Caps Lock / Function / NumericPad flags never break shortcuts.
        let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])

        // Control+Tab / Control+Shift+Tab tab cycling (keyCode 48 == Tab).
        if flags == [.control] && event.keyCode == 48 {
            prismSelectNextTab(nil)
            return true
        }
        if flags == [.control, .shift] && event.keyCode == 48 {
            prismSelectPreviousTab(nil)
            return true
        }

        // Shift+Command+Backspace (keyCode 51) -> Clear Browsing Data.
        if flags == [.command, .shift] && event.keyCode == 51 {
            prismOpenClearBrowsingData(nil)
            return true
        }

        guard let chars = event.charactersIgnoringModifiers?.lowercased() else {
            return false
        }

        // Handle ⌘= and ⌘+ for Zoom In, ⌘- for Zoom Out, ⌘0 for Actual Size, ⌘F Find, ⌘D Bookmark,
        // ⌘Y History, ⌘P Print, ⌘S Save Page As.
        if let devShortcut = DeveloperShortcutMatcher.match(event: event) {
            switch devShortcut {
            case .toggleDevTools:
                prismOpenDevTools(nil)
            case .openConsole:
                prismOpenDevToolsConsole(nil)
            case .inspectElement:
                prismInspectElement(nil)
            case .toggleDeviceToolbar:
                prismToggleDeviceToolbar(nil)
            case .viewPageSource:
                prismViewPageSource(nil)
            case .printPage:
                prismPrintPage(nil)
            case .savePage:
                prismSavePageAs(nil)
            }
            return true
        }

        if flags == [.command] {
            switch chars {
            case "=", "+":
                prismZoomIn(nil)
                return true
            case "-":
                prismZoomOut(nil)
                return true
            case "0":
                prismResetZoom(nil)
                return true
            case "f":
                prismOpenFindBar(nil)
                return true
            case "d":
                prismBookmarkCurrentPage(nil)
                return true
            case "y":
                prismOpenHistoryPage(nil)
                return true
            case "p":
                prismPrintPage(nil)
                return true
            case "s":
                prismSavePageAs(nil)
                return true
            default:
                break
            }
        } else if flags == [.command, .shift] {
            switch chars {
            case "=", "+":
                prismZoomIn(nil)
                return true
            case "n":
                prismNewIncognitoWindow(nil)
                return true
            case "t":
                prismReopenClosedTab(nil)
                return true
            case "b":
                prismToggleBookmarksBar(nil)
                return true
            default:
                break
            }
        } else if flags == [.command, .option] {
            switch chars {
            case "b":
                prismOpenBookmarksManager(nil)
                return true
            case "l":
                prismOpenDownloadsPage(nil)
                return true
            case "i":
                prismOpenDevTools(nil)
                return true
            case "u":
                prismViewPageSource(nil)
                return true
            default:
                break
            }
        }

        return false
    }

    private func syncToolbarWithActiveTab(forceSyncAddressField: Bool = false) {
        guard let active = tabManager.activeTab else {
            toolbarView.updateNavigationState(
                url: "",
                canGoBack: false,
                canGoForward: false,
                isLoading: false,
                blockedCount: 0,
                shieldMode: .standard,
                forceSyncAddressField: forceSyncAddressField
            )
            toolbarView.setCurrentPageBookmarked(false)
            return
        }

        toolbarView.updateNavigationState(
            url: active.url,
            canGoBack: active.canGoBack,
            canGoForward: active.canGoForward,
            isLoading: active.isLoading,
            blockedCount: active.blockedCount,
            shieldMode: active.shieldMode,
            forceSyncAddressField: forceSyncAddressField
        )
        toolbarView.setCurrentPageBookmarked(isURLBookmarked(active.url))

        if let popoverVM = shieldsPopoverViewModel, popoverVM.origin == active.currentOrigin {
            popoverVM.updateBlockedCount(active.blockedCount)
        }
    }

    public func performCleanupOnClose() {
        guard !hasCleanedUpOnClose else { return }
        hasCleanedUpOnClose = true

        memoryHintsTask?.cancel()
        memoryHintsTask = nil
        omniboxSuggestionsTask?.cancel()
        omniboxSuggestionsTask = nil
        omniboxQueryGeneration &+= 1
        bookmarkHistoryStore.flushPendingPersistence()

        observerBox.removeAll()
        systemObserverBox.removeAll()
        downloadsCancellable?.cancel()
        downloadsCancellable = nil
        remoteMcpTunnelCancellable?.cancel()
        remoteMcpTunnelCancellable = nil
        localMcpStatusCancellable?.cancel()
        localMcpStatusCancellable = nil
        sidePanelMcpBridge.stopAutoBridge(statusMessage: nil)
        sidePanelMcpBridgePopoverController.close()
        overflowMenuController.close()
        extensionPopoverController.close()
        extensionPopupController.close()
        profilePopoverController.close()
        pageQRCodePopoverController.close()
        toolbarView.dismissOmniboxSuggestions()
        closeEmbeddedDevToolsAndDeviceMode()
        startupAndChromeApplier.invalidate()
        shieldsPolicyApplier.stopObserving()
        privacyAndClearDataApplier.stopObserving()
        languageDownloadAutofillApplier.stop()
        accessibilityAndSystemApplier.stopObserving()
        SuppressedChromeWindowRouter.shared.unregister(self)
        workflowRecorderPopoverController.close()
        multiAiRelayPopoverController.close()
        multiAiRelayEngine.emergencyStop()

        _ = liveActionCoordinator.triggerHardwareEscTakeover()
        oraAISidebarView?.cancelActiveGeneration()
        oraAISidebarView = nil

        shieldsPopover?.close()
        shieldsPopover = nil
        shieldsPopoverViewModel = nil

        aiToolboxPanelController.close()

        tabSearchPopover?.close()
        tabSearchPopover = nil

        webContentContainer.showInternalPageView(nil)
        settingsHostingView = nil
        newTabHostingView = nil
        historyHostingView = nil
        bookmarksHostingView = nil
        downloadsHostingView = nil
        viewSourceHostingView = nil
        devToolsOwnerTabID = nil
        lastSettingsInjectedByTabID.removeAll()
        lastPersistedVisitByTabID.removeAll()
        lastIndexedMemoryByTabID.removeAll()
        lastInjectedExtensionByTabID.removeAll()
        lastSyncedFaviconByTabID.removeAll()
        observedDebugHostAddresses.removeAll()
        recorderNodeIDByTabAndSelector.removeAll()
        nextRecorderNodeIDByTab.removeAll()
        lastRecordedPageURLByTab.removeAll()

        if let sideHandle = sidePanelController.cefHostHandle {
            detachCefHostSafely(sideHandle)
        }
        sidePanelController.teardown()

        // `tabManager.teardownAllTabs()` invokes `tabManager(_:willDestroyCefHost:for:)` before
        // each tab tears down its `CefHost`, guaranteeing ABA-safe detachment without duplicates.
        tabManager.teardownAllTabs()
        dualTargetCdpBridge.hostProvider = nil
        dualTargetHostProvider = nil

        delegate?.browserWindowControllerWillClose(self)
    }

    private func detachCefHostSafely(_ handle: OpaquePointer, tabID: UUID? = nil) {
        let addr = UInt(bitPattern: handle)
        if observedDebugHostAddresses.remove(addr) != nil {
            cefLiveDebugBridge.stopObservingPageEvents(on: handle)
        }
        if let tabID, let tab = tabManager.tabs.first(where: { $0.id == tabID }) {
            _ = AuthenticatedSessionBridgeServer.shared.revokeDomSubscriptions(
                forTargetID: tab.targetID,
                cefHandle: handle,
                debugBridge: cefLiveDebugBridge
            )
        }
        dualTargetCdpBridge.detachHost(handle)
        detachedCefHostAddresses.append(addr)
        if let tabID {
            onDidDetachCefHost?(handle, tabID)
        }
    }

    // MARK: - NSWindowDelegate (Including macOS Full-Screen Auto-Hide Linkage)

    public func windowDidBecomeKey(_ notification: Notification) {
        refreshGuardRelaxedBadge(animated: false)
    }

    public func windowDidResize(_ notification: Notification) {
        tabStripView.recalculateTabWidths()
        webContentContainer.syncActiveTabSizeIfNeeded(force: false)
    }

    public func windowWillUseStandardFrame(
        _ window: NSWindow,
        defaultFrame newFrame: NSRect
    ) -> NSRect {
        window.screen?.visibleFrame ?? NSScreen.main?.visibleFrame ?? newFrame
    }

    /// Toggles the browser window between 100% of the active screen's visible frame (flush below
    /// the menu bar and above the Dock) and its pre-zoom frame. Safely recovers windows that were
    /// previously oversized or positioned partially off-screen.
    public func toggleZoomToVisibleScreenFrame(
        animated: Bool = true,
        targetVisibleFrameOverride: NSRect? = nil
    ) {
        guard let window else { return }
        guard !window.styleMask.contains(.fullScreen) else { return }

        guard let visibleFrame = targetVisibleFrameOverride
            ?? window.screen?.visibleFrame
            ?? NSScreen.main?.visibleFrame
        else {
            window.performZoom(nil)
            return
        }

        let current = window.frame
        let isAlreadyMaximizedToVisibleFrame =
            abs(current.origin.x - visibleFrame.origin.x) <= 2.0
            && abs(current.origin.y - visibleFrame.origin.y) <= 2.0
            && abs(current.width - visibleFrame.width) <= 2.0
            && abs(current.height - visibleFrame.height) <= 2.0

        if isAlreadyMaximizedToVisibleFrame {
            let fallbackWidth = min(1280, max(window.minSize.width, visibleFrame.width * 0.8))
            let fallbackHeight = min(840, max(window.minSize.height, visibleFrame.height * 0.82))
            let fallbackFrame = NSRect(
                x: floor(visibleFrame.midX - fallbackWidth / 2.0),
                y: floor(visibleFrame.midY - fallbackHeight / 2.0),
                width: fallbackWidth,
                height: fallbackHeight
            )
            let restoreFrame = frameBeforeScreenZoom ?? fallbackFrame
            frameBeforeScreenZoom = nil
            window.setFrame(restoreFrame, display: true, animate: animated)
        } else {
            let isWithinVisibleBounds =
                current.width <= visibleFrame.width + 2.0
                && current.height <= visibleFrame.height + 2.0
                && current.minY >= visibleFrame.minY - 2.0
                && current.maxY <= visibleFrame.maxY + 2.0
            if isWithinVisibleBounds {
                frameBeforeScreenZoom = current
            } else {
                let clampedWidth = min(max(window.minSize.width, current.width), visibleFrame.width * 0.85)
                let clampedHeight = min(max(window.minSize.height, current.height), visibleFrame.height * 0.85)
                frameBeforeScreenZoom = NSRect(
                    x: floor(visibleFrame.midX - clampedWidth / 2.0),
                    y: floor(visibleFrame.midY - clampedHeight / 2.0),
                    width: clampedWidth,
                    height: clampedHeight
                )
            }
            window.setFrame(visibleFrame, display: true, animate: animated)
        }

        tabStripView.recalculateTabWidths()
        webContentContainer.syncActiveTabSizeIfNeeded(force: true)
    }

    public func windowWillEnterFullScreen(_ notification: Notification) {
        sidePanelController.setWindowFullScreen(true, animated: true)
        refreshOverflowMenuStateIfShown()
    }

    public func windowDidExitFullScreen(_ notification: Notification) {
        sidePanelController.setWindowFullScreen(false, animated: true)
        refreshOverflowMenuStateIfShown()
    }

    public func windowWillClose(_ notification: Notification) {
        performCleanupOnClose()
    }

    // MARK: - Standard macOS Responder Chain Actions (`BrowserMenuActions`)

    @objc public func prismNewWindow(_ sender: Any?) {
        delegate?.browserWindowControllerDidRequestNewWindow(self)
    }

    @objc public func prismNewIncognitoWindow(_ sender: Any?) {
        delegate?.browserWindowControllerDidRequestNewIncognitoWindow(self)
    }

    @objc public func prismNewTab(_ sender: Any?) {
        tabManager.createTab(url: AddressBarInputResolver.defaultHomeURL, select: true)
        toolbarView.focusAddressBar()
    }

    @objc public func prismCloseTab(_ sender: Any?) {
        tabManager.closeActiveTab()
    }

    @objc public func prismReopenClosedTab(_ sender: Any?) {
        _ = tabManager.reopenLastClosedTab()
    }

    @objc public func prismBookmarkCurrentPage(_ sender: Any?) {
        guard let tab = tabManager.activeTab else { return }
        guard let safeURL = MigrationURLSanitizer.sanitize(tab.url) else {
            toolbarView.setCurrentPageBookmarked(false)
            return
        }

        if !isURLBookmarked(safeURL) {
            let trimmedTitle = tab.title.trimmingCharacters(in: .whitespacesAndNewlines)
            let bookmark = ImportedBookmark(
                url: safeURL,
                title: trimmedTitle.isEmpty ? AddressBarInputResolver.displayTitle(for: safeURL) : trimmedTitle,
                folderPath: ["Bookmarks Bar"],
                sourceBrowser: .chrome,
                dateAdded: Date(),
                faviconURL: tab.faviconURL
            )
            _ = try? bookmarkHistoryStore.merge(bookmarks: [bookmark], history: [])
            BookmarkHistoryBroadcast.postDidChange(center: notificationCenter)
        }

        bookmarksBarView.refresh(from: bookmarkHistoryStore)
        toolbarView.setCurrentPageBookmarked(isURLBookmarked(safeURL))
    }

    @objc public func prismFocusAddressBar(_ sender: Any?) {
        toolbarView.focusAddressBar()
    }

    @objc public func prismReloadPage(_ sender: Any?) {
        tabManager.reloadActiveTab()
    }

    @objc public func prismStopLoading(_ sender: Any?) {
        tabManager.stopLoadingActiveTab()
    }

    @objc public func prismGoBack(_ sender: Any?) {
        tabManager.goBackActiveTab()
    }

    @objc public func prismGoForward(_ sender: Any?) {
        tabManager.goForwardActiveTab()
    }

    @objc public func prismSelectTabByShortcut(_ sender: Any?) {
        guard let menuItem = sender as? NSMenuItem else { return }
        tabManager.selectTab(shortcutNumber: menuItem.tag)
    }

    @objc public func prismSelectNextTab(_ sender: Any?) {
        _ = tabManager.selectNextTab()
    }

    @objc public func prismSelectPreviousTab(_ sender: Any?) {
        _ = tabManager.selectPreviousTab()
    }

    @objc public func prismZoomIn(_ sender: Any?) {
        _ = tabManager.zoomInActiveTab()
        refreshOverflowMenuStateIfShown()
    }

    @objc public func prismZoomOut(_ sender: Any?) {
        _ = tabManager.zoomOutActiveTab()
        refreshOverflowMenuStateIfShown()
    }

    @objc public func prismResetZoom(_ sender: Any?) {
        _ = tabManager.resetZoomActiveTab()
        refreshOverflowMenuStateIfShown()
    }

    @objc public func prismOpenFindBar(_ sender: Any?) {
        showFindBar()
    }

    @objc public func prismToggleBookmarksBar(_ sender: Any?) {
        let nextVisible = !bookmarksBarView.isBarVisible
        bookmarksBarDisplayMode = nextVisible ? .always : .never
        if nextVisible {
            refreshBookmarksBar()
        }
        bookmarksBarView.setBarVisible(nextVisible, animated: true)
        preferencesStore?.set(nextVisible, forKey: Self.bookmarksBarVisibleDefaultsKey)
        preferencesStore?.set(bookmarksBarDisplayMode.rawValue, forKey: Self.bookmarksBarDisplayModeDefaultsKey)
        _settingsViewModel?.bookmarksBarDisplayMode = bookmarksBarDisplayMode
        window?.contentView?.layoutSubtreeIfNeeded()
        webContentContainer.syncActiveTabSizeIfNeeded(force: true)
    }

    @objc public func prismToggleSidePanel(_ sender: Any?) {
        if sidePanelController.isVisible {
            sidePanelController.close(animated: true)
        } else {
            _ = try? sidePanelController.open(layoutMode: .expanded, animated: true)
        }
        toolbarView.setSidePanelActive(sidePanelController.isVisible)
        webContentContainer.notifySidePanelLayoutDidChange()
    }

    @objc public func prismOpenOraAI(_ sender: Any?) {
        let oraView = ensureOraAISidebarView()
        sidePanelController.setCustomPanelView(oraView)
        sidePanelController.showOraAIPanel(animated: true)
        toolbarView.setSidePanelActive(sidePanelController.isVisible)
        webContentContainer.notifySidePanelLayoutDidChange()
    }

    @objc public func prismOpenExtensionStore(_ sender: Any?) {
        tabManager.createTab(url: ChromeExtensionManager.chromeWebStoreURLString, select: true)
    }

    @objc public func prismOpenProfiles(_ sender: Any?) {
        _ = openSettingsInTab(selecting: .migration)
        delegate?.browserWindowController(self, didRequestSettingsTab: .migration)
    }

    @objc public func prismOpenHistoryURL(_ sender: Any?) {
        guard let menuItem = sender as? NSMenuItem,
              let url = menuItem.representedObject as? String,
              !url.isEmpty
        else {
            return
        }
        tabManager.navigateActiveTab(to: url)
    }

    @objc public func prismOpenHistoryPage(_ sender: Any?) {
        _ = openOrFocusInternalPage(url: AddressBarInputResolver.historyURL)
    }

    @objc public func prismOpenBookmarksManager(_ sender: Any?) {
        _ = openOrFocusInternalPage(url: AddressBarInputResolver.bookmarksURL)
    }

    @objc public func prismOpenDownloadsPage(_ sender: Any?) {
        _ = openOrFocusInternalPage(url: AddressBarInputResolver.downloadsURL)
    }

    @objc public func prismOpenExtensionsSettings(_ sender: Any?) {
        _ = openSettingsInTab(selecting: .extensions)
        delegate?.browserWindowController(self, didRequestSettingsTab: .extensions)
    }

    @objc public func prismOpenClearBrowsingData(_ sender: Any?) {
        _ = openSettingsInTab(selecting: .security)
        delegate?.browserWindowController(self, didRequestSettingsTab: .security)
    }

    @objc public func prismPrintPage(_ sender: Any?) {
        tabManager.activeTab?.printPage()
    }

    @objc public func prismSavePageAs(_ sender: Any?) {
        guard let activeTab = tabManager.activeTab else { return }
        let savePanel = NSSavePanel()
        savePanel.canCreateDirectories = true
        savePanel.allowedContentTypes = [.html]
        let sanitizedBaseName = activeTab.title
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let baseName = sanitizedBaseName.isEmpty ? "page" : String(sanitizedBaseName.prefix(80))
        savePanel.nameFieldStringValue = "\(baseName).html"

        let capturedURL = activeTab.url
        let capturedTitle = activeTab.title
        let handleResponse: @MainActor (NSApplication.ModalResponse) -> Void = { response in
            guard response == .OK, let destinationURL = savePanel.url else { return }
            activeTab.fetchPageSource { htmlSource in
                let contentToWrite: String
                if let htmlSource, !htmlSource.isEmpty {
                    contentToWrite = htmlSource
                } else {
                    let escapedTitle = Self.escapeHTMLText(capturedTitle)
                    let escapedURL = Self.escapeHTMLText(capturedURL)
                    contentToWrite = """
                    <!DOCTYPE html>
                    <html>
                    <head><meta charset="utf-8"><title>\(escapedTitle)</title></head>
                    <body><p>Saved from \(escapedURL)</p></body>
                    </html>
                    """
                }
                try? contentToWrite.write(to: destinationURL, atomically: true, encoding: .utf8)
            }
        }

        if let window {
            savePanel.beginSheetModal(for: window, completionHandler: handleResponse)
        } else {
            savePanel.begin(completionHandler: handleResponse)
        }
    }

    @objc public func prismCopyCurrentURL(_ sender: Any?) {
        guard let url = tabManager.activeTab?.url, !url.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(url, forType: .string)
    }

    @objc public func prismOpenDevTools(_ sender: Any?) {
        toggleEmbeddedDevTools(initialPanel: nil)
    }

    @objc public func prismOpenDevToolsConsole(_ sender: Any?) {
        openEmbeddedDevTools(inspectPoint: nil, initialPanel: .console)
    }

    @objc public func prismInspectElement(_ sender: Any?) {
        openEmbeddedDevTools(inspectPoint: nil, initialPanel: .elements)
    }

    @objc public func prismToggleDeviceToolbar(_ sender: Any?) {
        toggleDeviceEmulationToolbar()
    }

    @objc public func prismViewPageSource(_ sender: Any?) {
        guard let activeTab = tabManager.activeTab, !activeTab.isInternalPage else { return }
        if let viewSourceURL = ViewSourceURLHelper.makeViewSourceURL(for: activeTab.url) {
            tabManager.createTab(url: viewSourceURL, select: true)
        } else {
            activeTab.viewPageSource()
        }
    }

    @objc public func prismToggleFullScreen(_ sender: Any?) {
        window?.toggleFullScreen(sender)
    }

    @objc public func prismOpenMigrationSettings(_ sender: Any?) {
        _ = openSettingsInTab(selecting: .migration)
        delegate?.browserWindowController(self, didRequestSettingsTab: .migration)
    }

    @objc public func prismOpenSettings(_ sender: Any?) {
        _ = openSettingsInTab(selecting: nil)
        delegate?.browserWindowController(self, didRequestSettingsTab: nil)
    }

    @objc public func checkForUpdates(_ sender: Any?) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            _ = try? await self.updateController.checkForUpdates()
        }
    }

    @objc public func prismEmergencyCancelAgent(_ sender: Any?) {
        _ = triggerEmergencyAgentCancel()
    }

    public override func cancelOperation(_ sender: Any?) {
        _ = handleEscapeKeyAction()
    }

    // MARK: - TabManagerDelegate

    public func tabManager(_ manager: TabManager, didAddTab tab: TabItem, selected: Bool) {
        if let hostView = tab.hostView {
            webContentContainer.mountView(
                hostView,
                forTabID: tab.id,
                cefHandle: tab.cefHost,
                makeActive: selected
            )
        }
        if defaultPageZoomPercent != BrowserPreferencesStore.defaultPageZoomPercent && !tab.isInternalPage {
            let cefLevel = log(Double(defaultPageZoomPercent) / 100.0) / log(1.2)
            _ = tab.setZoomLevel(cefLevel)
        }
        tab.onContextMenuRequested = { [weak self] sourceTab, menuToken, payloadJSON in
            self?.handleTabContextMenuRequest(
                tab: sourceTab,
                menuToken: menuToken,
                payloadJSON: payloadJSON
            )
        }
        recordBrowsingVisitIfNeeded(for: tab)
        attachLiveDebugObserversIfNeeded(for: tab)
        installActivePageHooksIfNeeded(for: tab)
        syncExtensionsForTabIfNeeded(tab, isSelected: selected)
        applySettingsPageInjectionsIfNeeded(for: tab)
        syncFaviconForTabIfNeeded(tab)
        tabStripView.syncTabs(manager.stripSnapshots(), animated: false)
        if useVerticalTabs {
            verticalTabSidebarView.syncTabs(manager.stripSnapshots(), hostStripView: tabStripView)
        }
    }

    public func tabManager(_ manager: TabManager, didSelectTab tab: TabItem?) {
        toolbarView.dismissOmniboxSuggestions()
        if let ownerID = devToolsOwnerTabID, ownerID != tab?.id {
            closeEmbeddedDevToolsAndDeviceMode()
        }
        if let tab {
            if !tab.isInternalPage && webContentContainer.isShowingInternalPage {
                webContentContainer.showInternalPageView(nil)
            }
            if let hostView = tab.hostView {
                webContentContainer.mountView(
                    hostView,
                    forTabID: tab.id,
                    cefHandle: tab.cefHost,
                    makeActive: true
                )
            } else {
                webContentContainer.showTab(tab.id)
            }
            updateWindowTitle(for: tab)
            attachLiveDebugObserversIfNeeded(for: tab)
            installActivePageHooksIfNeeded(for: tab)
            syncExtensionsForTabIfNeeded(tab, isSelected: true)
            applySettingsPageInjectionsIfNeeded(for: tab)
        }
        oraAISidebarView?.notifyActiveTabChanged()
        scheduleActiveTabMemoryHintsIfNeeded(force: true)
        syncActiveTabInternalPage()
        applyEffectiveBookmarksBarVisibility(animated: false)
        tabStripView.syncTabs(manager.stripSnapshots(), animated: true)
        if useVerticalTabs {
            verticalTabSidebarView.syncTabs(manager.stripSnapshots(), hostStripView: tabStripView)
        }
        syncToolbarWithActiveTab(forceSyncAddressField: true)
        refreshOverflowMenuStateIfShown()
    }

    public func tabManager(_ manager: TabManager, didUpdateTab tab: TabItem) {
        if dualTargetCdpBridge.isZeroAiBlocked(url: tab.url) {
            _ = AuthenticatedSessionBridgeServer.shared.revokeDomSubscriptions(
                forTargetID: tab.targetID,
                cefHandle: tab.cefHost,
                debugBridge: cefLiveDebugBridge
            )
        }
        recordBrowsingVisitIfNeeded(for: tab)
        attachLiveDebugObserversIfNeeded(for: tab)
        installActivePageHooksIfNeeded(for: tab)
        let isSelected = (manager.selectedTabID == tab.id)
        syncExtensionsForTabIfNeeded(tab, isSelected: isSelected)
        applySettingsPageInjectionsIfNeeded(for: tab)
        syncFaviconForTabIfNeeded(tab)
        let tabSnapshot = manager.snapshot(for: tab)
        tabStripView.updateTab(tabSnapshot, animated: false)
        if useVerticalTabs {
            verticalTabSidebarView.updateTab(tabSnapshot)
        }
        if isSelected {
            updateWindowTitle(for: tab)
            oraAISidebarView?.notifyActiveTabChanged()
            scheduleActiveTabMemoryHintsIfNeeded()
            if tab.isInternalPage || webContentContainer.isShowingInternalPage {
                syncActiveTabInternalPage()
            }
            applyEffectiveBookmarksBarVisibility(animated: false)
            syncToolbarWithActiveTab()
            refreshOverflowMenuStateIfShown()
        } else if manager.activeTab?.isNewTabPage == true
                    && manager.totalBlockedRequests != lastNewTabBlockedCountRendered
        {
            syncActiveTabInternalPage()
        }
    }

    public func tabManager(_ manager: TabManager, didCloseTabWithID id: UUID) {
        if devToolsOwnerTabID == id {
            closeEmbeddedDevToolsAndDeviceMode()
        }
        lastSettingsInjectedByTabID.removeValue(forKey: id)
        lastPersistedVisitByTabID.removeValue(forKey: id)
        lastIndexedMemoryByTabID.removeValue(forKey: id)
        lastInjectedExtensionByTabID.removeValue(forKey: id)
        lastSyncedFaviconByTabID.removeValue(forKey: id)
        lastSessionHistoryKeyByTabID.removeValue(forKey: id)
        if lastMemoryHintsKey?.tabID == id {
            lastMemoryHintsKey = nil
        }
        recorderNodeIDByTabAndSelector.removeValue(forKey: id)
        nextRecorderNodeIDByTab.removeValue(forKey: id)
        lastRecordedPageURLByTab.removeValue(forKey: id)
        webContentContainer.unmountTab(id)
        let snapshots = manager.stripSnapshots()
        tabStripView.syncTabs(snapshots, animated: false)
        if useVerticalTabs {
            verticalTabSidebarView.syncTabs(snapshots, hostStripView: tabStripView)
        }
        refreshOverflowMenuStateIfShown()
    }

    private func updateToolbarExtensionStoreIndicator(for storePage: ChromeWebStorePageInfo?) {
        let canInstall = storePage.map { !extensionManager.isInstalled(extensionID: $0.extensionID) } ?? false
        toolbarView.setExtensionStoreInstallAvailable(
            canInstall,
            extensionName: canInstall ? storePage?.displayName : nil
        )
    }

    private func syncChromeWebStoreUIForOpenTabs() {
        extensionManager.syncChromeWebStoreInstalledStateToCef()
        for tab in tabManager.tabs where !tab.isInternalPage {
            guard let handle = tab.cefHost else { continue }
            let lowerURL = tab.url.lowercased()
            if lowerURL.hasPrefix("https://chromewebstore.google.com")
                || lowerURL.hasPrefix("https://chrome.google.com/webstore")
            {
                _ = extensionManager.syncChromeWebStoreUI(on: handle)
            }
        }
    }

    private func syncExtensionsForTabIfNeeded(_ tab: TabItem, isSelected: Bool) {
        if isSelected {
            extensionManager.updateActivePage(url: tab.url, title: tab.title)
            updateToolbarExtensionStoreIndicator(for: extensionManager.detectedStorePage)
        }

        guard !tab.isInternalPage,
              !tab.isLoading,
              let handle = tab.cefHost,
              let parsed = URL(string: tab.url),
              let scheme = parsed.scheme?.lowercased(),
              scheme == "http" || scheme == "https"
        else {
            return
        }

        let lowerURL = tab.url.lowercased()
        if lowerURL.hasPrefix("https://chromewebstore.google.com")
            || lowerURL.hasPrefix("https://chrome.google.com/webstore")
        {
            _ = extensionManager.syncChromeWebStoreUI(on: handle)
            return
        }

        let previous = lastInjectedExtensionByTabID[tab.id]
        let needsInject = (previous == nil)
            || (previous?.url != tab.url)
            || (tab.loadEndCount > (previous?.loadEndCount ?? -1))
        guard needsInject else { return }

        lastInjectedExtensionByTabID[tab.id] = (url: tab.url, loadEndCount: tab.loadEndCount)
        _ = extensionManager.applyMatchingContentScripts(to: handle, pageURL: tab.url)
    }

    private func syncFaviconForTabIfNeeded(_ tab: TabItem) {
        // Anti-pollution gate:
        // 1. Never persist a favicon while the tab is still loading (avoids writing the prior
        //    site's lingering icon into a newly navigated bookmark/cache mid-transition).
        // 2. Require an explicit favicon report belonging to the current navigation (`hasResolvedFaviconForCurrentNavigation`).
        // 3. Cross-check the underlying CEF host's current URL origin and favicon URL so stale
        //    Swift/CEF state cannot race across a navigation boundary.
        guard !tab.isInternalPage,
              !tab.isLoading,
              tab.hasResolvedFaviconForCurrentNavigation,
              let rawFavicon = tab.faviconURL?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawFavicon.isEmpty,
              let safePageURL = MigrationURLSanitizer.sanitize(tab.url),
              let safeFaviconURL = MigrationURLSanitizer.sanitize(rawFavicon)
        else {
            return
        }

        if let cefHandle = tab.cefHost {
            var urlBuffer = [CChar](repeating: 0, count: Int(PRISM_CEF_MAX_URL_LEN))
            let urlLen = prism_cef_host_copy_current_url(cefHandle, &urlBuffer, urlBuffer.count)
            if urlLen > 0 {
                let hostURL = urlBuffer.withUnsafeBufferPointer { ptr in
                    String(cString: ptr.baseAddress!)
                }
                if !hostURL.isEmpty,
                   hostURL.caseInsensitiveCompare(AddressBarInputResolver.blankURL) != .orderedSame,
                   AddressBarInputResolver.origin(for: hostURL) != AddressBarInputResolver.origin(for: safePageURL)
                {
                    return
                }
            }

            var favBuffer = [CChar](repeating: 0, count: Int(PRISM_CEF_MAX_URL_LEN))
            let favLen = prism_cef_host_copy_favicon_url(cefHandle, &favBuffer, favBuffer.count)
            guard favLen > 0 else {
                return
            }
            let hostFavicon = favBuffer.withUnsafeBufferPointer { ptr in
                String(cString: ptr.baseAddress!)
            }.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !hostFavicon.isEmpty, hostFavicon == rawFavicon else {
                return
            }
        }

        if let previous = lastSyncedFaviconByTabID[tab.id],
           previous.url == safePageURL,
           previous.faviconURL == safeFaviconURL
        {
            return
        }
        lastSyncedFaviconByTabID[tab.id] = (url: safePageURL, faviconURL: safeFaviconURL)

        FaviconCache.shared.recordResolvedFavicon(
            forPageURL: safePageURL,
            iconURL: safeFaviconURL
        )
        _ = bookmarkHistoryStore.updateFaviconURLAsync(
            safeFaviconURL,
            forPageURL: safePageURL,
            notificationCenter: notificationCenter
        )
    }

    public func tabManager(_ manager: TabManager, didReorderTabs tabs: [TabItem]) {
        let snapshots = manager.stripSnapshots()
        tabStripView.syncTabs(snapshots, animated: false)
        if useVerticalTabs {
            verticalTabSidebarView.syncTabs(snapshots, hostStripView: tabStripView)
        }
    }

    public func tabManager(_ manager: TabManager, didHibernateTab tab: TabItem, record: HibernatedTabRecord) {
        webContentContainer.unmountTab(tab.id)
        let snap = manager.snapshot(for: tab)
        tabStripView.updateTab(snap, animated: false)
        if useVerticalTabs {
            verticalTabSidebarView.updateTab(snap)
        }
    }

    public func tabManager(_ manager: TabManager, willDestroyCefHost handle: OpaquePointer, for tab: TabItem) {
        // Proactively detach from `DualTargetCdpBridge` BEFORE `prism_cef_host_destroy(handle)`
        // so freed pointer addresses cannot collide under heap-address reuse (ABA).
        detachCefHostSafely(handle, tabID: tab.id)
    }

    public func tabManager(_ manager: TabManager, didWakeTab tab: TabItem, result: HibernationWakeResult) {
        if let hostView = tab.hostView {
            webContentContainer.mountView(
                hostView,
                forTabID: tab.id,
                cefHandle: tab.cefHost,
                makeActive: manager.selectedTabID == tab.id
            )
        }
        let snap = manager.snapshot(for: tab)
        tabStripView.updateTab(snap, animated: false)
        if useVerticalTabs {
            verticalTabSidebarView.updateTab(snap)
        }
        if manager.selectedTabID == tab.id {
            updateWindowTitle(for: tab)
            syncActiveTabInternalPage()
            applyEffectiveBookmarksBarVisibility(animated: false)
            syncToolbarWithActiveTab()
        }
    }

    public func tabManagerDidCloseLastTab(_ manager: TabManager) {
        // Closing the final tab closes the browser window cleanly.
        if let window {
            window.close()
        }
        performCleanupOnClose()
    }

    // MARK: - TabStripViewDelegate

    public func tabStripView(_ view: TabStripView, didSelectTabWithID id: UUID) {
        tabManager.selectTab(id: id)
    }

    public func tabStripView(_ view: TabStripView, didCloseTabWithID id: UUID) {
        tabManager.closeTab(id: id)
    }

    public func tabStripViewDidRequestNewTab(_ view: TabStripView) {
        prismNewTab(view)
    }

    public func tabStripView(_ view: TabStripView, didMoveTabFrom sourceIndex: Int, to destinationIndex: Int) {
        _ = tabManager.moveTab(from: sourceIndex, to: destinationIndex)
    }

    public func tabStripView(_ view: TabStripView, didClickTabSearchButton anchorView: NSView) {
        toggleTabSearchPopover(relativeTo: anchorView)
    }

    public func tabStripViewDidDoubleClickEmptySpace(_ view: TabStripView) {
        let shouldAnimate = (window?.isVisible == true)
            && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        toggleZoomToVisibleScreenFrame(animated: shouldAnimate)
    }

    public func tabStripView(_ view: TabStripView, contextMenuForTabWithID id: UUID) -> NSMenu? {
        buildTabContextMenu(forTabID: id)
    }

    public func tabStripView(_ view: TabStripView, didToggleMuteForTabWithID id: UUID) {
        _ = tabManager.toggleMuteTab(id: id)
    }

    public func tabStripView(_ view: TabStripView, didToggleGroupCollapsed groupID: UUID) {
        _ = tabManager.toggleTabGroupCollapsed(id: groupID)
    }

    public func tabStripView(_ view: TabStripView, contextMenuForGroupWithID groupID: UUID) -> NSMenu? {
        buildTabGroupContextMenu(forGroupID: groupID)
    }

    /// Builds a Brave/Chrome-aligned native AppKit context menu for a tab group header pill,
    /// including dedicated controls for AI Control groups.
    public func buildTabGroupContextMenu(forGroupID groupID: UUID) -> NSMenu? {
        guard let group = tabManager.tabGroups.first(where: { $0.id == groupID }) else {
            return nil
        }
        let menu = NSMenu(title: group.name)
        menu.autoenablesItems = false

        if group.isAiManaged {
            let header = NSMenuItem(
                title: "✦ \(group.name)（AI 背景操控中，不影響您操作）",
                action: nil,
                keyEquivalent: ""
            )
            header.isEnabled = false
            menu.addItem(header)
            menu.addItem(.separator())

            if group.isAiActivelyOperating {
                menu.addItem(makeTabContextItem(title: "暫停 AI 活躍脈動提示") { [weak self] in
                    self?.tabManager.setAiGroupActivelyOperating(false)
                })
            }
            menu.addItem(makeTabContextItem(title: "解散整個「\(group.name)」群組（保留分頁）") { [weak self] in
                self?.dismissAiControlGroup()
            })
            menu.addItem(.separator())
        }

        menu.addItem(makeTabContextItem(title: group.isCollapsed ? "展開群組" : "折疊群組") { [weak self] in
            _ = self?.tabManager.toggleTabGroupCollapsed(id: groupID)
        })
        menu.addItem(makeTabContextItem(title: "重新命名群組…") { [weak self] in
            self?.promptRenameTabGroup(groupID: groupID)
        })

        let colorSubmenu = NSMenu(title: "變更群組顏色")
        colorSubmenu.autoenablesItems = false
        for color in TabGroupColor.allCases {
            let colorItem = makeTabContextItem(title: color.displayName) { [weak self] in
                _ = self?.tabManager.renameTabGroup(id: groupID, name: group.name, color: color)
            }
            colorItem.state = (group.color == color) ? .on : .off
            colorSubmenu.addItem(colorItem)
        }
        let colorRoot = NSMenuItem(title: "變更群組顏色", action: nil, keyEquivalent: "")
        colorRoot.submenu = colorSubmenu
        menu.addItem(colorRoot)

        return menu
    }

    // MARK: - Brave-Grade Tab Right-Click Context Menu & Vertical Tabs

    /// Switches between horizontal top tabs and the Brave-style Vertical Tabs sidebar,
    /// shifting toolbar traffic-light inset cleanly so native window controls never overlap.
    public func setUseVerticalTabs(_ enabled: Bool, persistAndBroadcast: Bool = true) {
        let changed = (useVerticalTabs != enabled)
        useVerticalTabs = enabled

        tabStripView.isHidden = enabled
        let targetStripHeight: CGFloat = enabled ? 0 : TabStripView.stripHeight
        if tabStripHeightConstraint?.constant != targetStripHeight {
            tabStripHeightConstraint?.constant = targetStripHeight
        }
        toolbarView.setTrafficLightInsetEnabled(enabled)
        verticalTabSidebarView.setSidebarVisible(enabled)

        let snapshots = tabManager.stripSnapshots()
        if enabled {
            verticalTabSidebarView.syncTabs(snapshots, hostStripView: tabStripView)
        } else {
            tabStripView.syncTabs(snapshots, animated: false)
        }

        if changed {
            window?.contentView?.layoutSubtreeIfNeeded()
            webContentContainer.syncActiveTabSizeIfNeeded(force: true)
        }

        if persistAndBroadcast {
            let store = BrowserPreferencesStore(userDefaults: preferencesStore)
            store.saveUseVerticalTabs(enabled)
            BrowserPreferencesBroadcast.postVerticalTabsChanged(enabled, center: notificationCenter)
        }
    }

    /// Builds the complete Brave-aligned native AppKit right-click context menu for any tab.
    /// Every item in this menu is backed by a real native AppKit/CEF/TabManager action (zero stubs).
    public func buildTabContextMenu(forTabID tabID: UUID) -> NSMenu {
        let menu = NSMenu(title: "分頁選單")
        menu.autoenablesItems = false
        guard let tab = tabManager.tabs.first(where: { $0.id == tabID }) else {
            return menu
        }

        let isHttpOrHttps: Bool = {
            guard !tab.isInternalPage,
                  let parsed = URL(string: tab.url),
                  let scheme = parsed.scheme?.lowercased(),
                  (scheme == "http" || scheme == "https"),
                  parsed.host != nil
            else {
                return false
            }
            return true
        }()

        // Section 1: Create, Group, Window, Container Isolation, Split View
        menu.addItem(makeTabContextItem(title: "在右側新增分頁") { [weak self] in
            _ = self?.tabManager.insertTabToRight(of: tabID)
        })

        if let currentGroup = tabManager.group(for: tab) {
            let groupSubmenu = NSMenu(title: "分頁群組")
            groupSubmenu.autoenablesItems = false
            if currentGroup.isAiManaged {
                groupSubmenu.addItem(makeTabContextItem(title: "釋放此分頁的 AI 操控並移出群組") { [weak self] in
                    _ = self?.tabManager.releaseTabFromAiControl(tabID: tabID)
                })
                groupSubmenu.addItem(makeTabContextItem(title: "解散整個「\(currentGroup.name)」群組") { [weak self] in
                    self?.dismissAiControlGroup()
                })
                groupSubmenu.addItem(.separator())
            }
            groupSubmenu.addItem(makeTabContextItem(title: currentGroup.isCollapsed ? "展開群組" : "折疊群組") { [weak self] in
                _ = self?.tabManager.toggleTabGroupCollapsed(id: currentGroup.id)
            })
            groupSubmenu.addItem(makeTabContextItem(title: "移至新群組") { [weak self] in
                _ = self?.tabManager.createTabGroup(withTabID: tabID)
            })
            groupSubmenu.addItem(makeTabContextItem(title: "從群組「\(currentGroup.name)」移除") { [weak self] in
                _ = self?.tabManager.removeTabFromGroup(tabID)
            })
            groupSubmenu.addItem(makeTabContextItem(title: "重新命名群組…") { [weak self] in
                self?.promptRenameTabGroup(groupID: currentGroup.id)
            })
            let colorSubmenu = NSMenu(title: "變更群組顏色")
            colorSubmenu.autoenablesItems = false
            for color in TabGroupColor.allCases {
                let colorItem = makeTabContextItem(title: color.displayName) { [weak self] in
                    _ = self?.tabManager.renameTabGroup(id: currentGroup.id, name: currentGroup.name, color: color)
                }
                colorItem.state = (currentGroup.color == color) ? .on : .off
                colorSubmenu.addItem(colorItem)
            }
            let colorRoot = NSMenuItem(title: "變更群組顏色", action: nil, keyEquivalent: "")
            colorRoot.submenu = colorSubmenu
            groupSubmenu.addItem(colorRoot)

            let otherGroups = tabManager.tabGroups.filter { $0.id != currentGroup.id }
            if !otherGroups.isEmpty {
                groupSubmenu.addItem(.separator())
                for grp in otherGroups {
                    groupSubmenu.addItem(makeTabContextItem(title: "移至「\(grp.name)」") { [weak self] in
                        _ = self?.tabManager.addTab(tabID, toGroup: grp.id)
                    })
                }
            }
            let groupParent = NSMenuItem(title: "分頁群組（\(currentGroup.name)）", action: nil, keyEquivalent: "")
            groupParent.submenu = groupSubmenu
            menu.addItem(groupParent)
        } else if tabManager.tabGroups.isEmpty {
            menu.addItem(makeTabContextItem(title: "將分頁加入新群組") { [weak self] in
                _ = self?.tabManager.createTabGroup(withTabID: tabID)
            })
        } else {
            let groupSubmenu = NSMenu(title: "將分頁加入群組")
            groupSubmenu.autoenablesItems = false
            groupSubmenu.addItem(makeTabContextItem(title: "新增群組") { [weak self] in
                _ = self?.tabManager.createTabGroup(withTabID: tabID)
            })
            groupSubmenu.addItem(.separator())
            for grp in tabManager.tabGroups {
                groupSubmenu.addItem(makeTabContextItem(title: "加入「\(grp.name)」") { [weak self] in
                    _ = self?.tabManager.addTab(tabID, toGroup: grp.id)
                })
            }
            let groupParent = NSMenuItem(title: "將分頁加入新群組", action: nil, keyEquivalent: "")
            groupParent.submenu = groupSubmenu
            menu.addItem(groupParent)
        }

        menu.addItem(makeTabContextItem(title: "將分頁移到新視窗") { [weak self] in
            self?.moveTabToNewWindow(tabID: tabID)
        })

        let containerSubmenu = NSMenu(title: "在容器中開啟")
        containerSubmenu.autoenablesItems = false
        containerSubmenu.addItem(makeTabContextItem(title: "無痕隔離視窗（獨立工作階段）", enabled: isHttpOrHttps) { [weak self] in
            self?.openTabInIncognitoContainer(tabID: tabID)
        })
        let profiles = profileManager.profiles.filter { !$0.isGuest }
        if !profiles.isEmpty {
            containerSubmenu.addItem(.separator())
            for profile in profiles {
                let suffix = (profile.id == activeProfile.id && !isIncognito) ? "（目前）" : ""
                containerSubmenu.addItem(makeTabContextItem(title: "設定檔：\(profile.name)\(suffix)", enabled: isHttpOrHttps) { [weak self] in
                    self?.openTabInProfileContainer(tabID: tabID, profile: profile)
                })
            }
        }
        let containerRoot = NSMenuItem(title: "在容器中開啟", action: nil, keyEquivalent: "")
        containerRoot.submenu = containerSubmenu
        containerRoot.isEnabled = isHttpOrHttps
        menu.addItem(containerRoot)

        let isSameURLInSplit = sidePanelController.isVisible
            && sidePanelController.hasLiveWebContents
            && (sidePanelController.currentUrl?.caseInsensitiveCompare(tab.url) == .orderedSame)
        if isSameURLInSplit {
            menu.addItem(makeTabContextItem(title: "關閉分割畫面") { [weak self] in
                self?.closeSplitViewForTab()
            })
        } else {
            menu.addItem(makeTabContextItem(title: "將分頁加入新的分割畫面", enabled: isHttpOrHttps) { [weak self] in
                self?.openTabInSplitView(tabID: tabID)
            })
        }

        menu.addItem(.separator())

        // Section 2: Reload, Duplicate, Pin, Tab Audio Mute, Site Audio Mute
        menu.addItem(makeTabContextItem(title: "重新載入") { [weak self] in
            _ = self?.tabManager.reloadTab(id: tabID)
        })
        menu.addItem(makeTabContextItem(title: "複製") { [weak self] in
            _ = self?.tabManager.duplicateTab(id: tabID)
        })
        menu.addItem(makeTabContextItem(title: tab.isPinned ? "取消固定" : "固定") { [weak self] in
            _ = self?.tabManager.togglePinTab(id: tabID)
        })
        menu.addItem(makeTabContextItem(title: tab.isAudioMuted ? "開啟分頁音訊" : "關閉分頁音訊") { [weak self] in
            _ = self?.tabManager.toggleMuteTab(id: tabID)
        })
        let siteMuted = tabManager.isSiteMuted(for: tab)
        menu.addItem(makeTabContextItem(title: siteMuted ? "開啟網站音訊" : "關閉網站音訊", enabled: isHttpOrHttps) { [weak self] in
            _ = self?.tabManager.toggleMuteSite(forTabID: tabID)
        })

        menu.addItem(.separator())

        // Section 3: Reading List & Native macOS Share (AirDrop / Devices; v1.0 omits E2EE cloud sync per AGENTS.md §1.3)
        let inReadingList = isTabInReadingList(url: tab.url)
        menu.addItem(makeTabContextItem(
            title: inReadingList ? "從閱讀清單移除" : "將分頁新增至閱讀清單",
            enabled: isHttpOrHttps
        ) { [weak self] in
            self?.toggleTabInReadingList(tabID: tabID)
        })
        menu.addItem(makeTabContextItem(title: "分享分頁…", enabled: isHttpOrHttps) { [weak self] in
            self?.shareTab(tabID: tabID)
        })

        menu.addItem(.separator())

        // Section 4: Close, Close Duplicates, Close Others, Close Tabs to the Right
        menu.addItem(makeTabContextItem(title: "關閉") { [weak self] in
            _ = self?.tabManager.closeTab(id: tabID)
        })
        menu.addItem(makeTabContextItem(title: "關閉重複的分頁", enabled: tabManager.hasDuplicateTabs) { [weak self] in
            _ = self?.tabManager.closeDuplicateTabs(keepingTabID: tabID)
        })
        menu.addItem(makeTabContextItem(
            title: "關閉其他分頁",
            enabled: tabManager.hasOtherClosableTabs(keepingTabID: tabID)
        ) { [weak self] in
            _ = self?.tabManager.closeOtherTabs(keepingTabID: tabID)
        })
        menu.addItem(makeTabContextItem(
            title: "關閉右側分頁",
            enabled: tabManager.hasClosableTabsToRight(ofTabID: tabID)
        ) { [weak self] in
            _ = self?.tabManager.closeTabsToRight(ofTabID: tabID)
        })

        menu.addItem(.separator())

        // Section 5: Reopen Closed Tab & Bookmark All Tabs
        menu.addItem(makeTabContextItem(title: "重新開啟已關閉分頁", enabled: tabManager.canReopenClosedTab) { [weak self] in
            _ = self?.tabManager.reopenLastClosedTab()
        })
        let bookmarkableTabCount = tabManager.tabs.filter { !$0.isInternalPage && MigrationURLSanitizer.sanitize($0.url) != nil }.count
        menu.addItem(makeTabContextItem(title: "將所有分頁加入書籤…", enabled: bookmarkableTabCount > 0) { [weak self] in
            _ = self?.bookmarkAllOpenTabs(promptForFolderName: self?.window?.isVisible == true)
        })

        menu.addItem(.separator())

        // Section 6: Vertical Tabs Toggle
        let verticalItem = makeTabContextItem(title: "使用垂直分頁") { [weak self] in
            guard let self else { return }
            self.setUseVerticalTabs(!self.useVerticalTabs, persistAndBroadcast: true)
        }
        verticalItem.state = useVerticalTabs ? .on : .off
        menu.addItem(verticalItem)

        return menu
    }

    private func makeTabContextItem(
        title: String,
        enabled: Bool = true,
        action: @escaping @MainActor () -> Void
    ) -> NSMenuItem {
        let item = NSMenuItem(
            title: title,
            action: #selector(handleTabContextMenuAction(_:)),
            keyEquivalent: ""
        )
        item.target = self
        item.representedObject = TabContextMenuActionBox(action)
        item.isEnabled = enabled
        return item
    }

    @objc private func handleTabContextMenuAction(_ sender: NSMenuItem) {
        guard let box = sender.representedObject as? TabContextMenuActionBox else { return }
        box.performAction()
    }

    /// Moves `tabID` into a fresh browser window (preserving URL, title, and mute state), then closes it here.
    @discardableResult
    public func moveTabToNewWindow(tabID: UUID) -> BrowserWindowController? {
        guard let delegate,
              let tab = tabManager.tabs.first(where: { $0.id == tabID })
        else {
            return nil
        }
        let targetURL = tab.url
        let targetTitle = tab.title
        let wasMuted = tab.isAudioMuted
        let spawned = delegate.browserWindowController(
            self,
            didRequestMoveTabToNewWindow: targetURL,
            title: targetTitle,
            isAudioMuted: wasMuted
        )
        _ = tabManager.closeTab(id: tabID)
        return spawned
    }

    /// Opens `tabID`'s URL inside a fresh isolated Incognito window (separate in-memory CEF request context).
    @discardableResult
    public func openTabInIncognitoContainer(tabID: UUID) -> BrowserWindowController? {
        guard let tab = tabManager.tabs.first(where: { $0.id == tabID }), !tab.isInternalPage else {
            return nil
        }
        if let windowManager = delegate as? WindowManager {
            return windowManager.openNewIncognitoWindow(initialURL: tab.url, show: true)
        }
        delegate?.browserWindowControllerDidRequestNewIncognitoWindow(self)
        return nil
    }

    /// Opens `tabID`'s URL inside a dedicated window switched to `profile`.
    @discardableResult
    public func openTabInProfileContainer(tabID: UUID, profile: BrowserProfile) -> BrowserWindowController? {
        guard let tab = tabManager.tabs.first(where: { $0.id == tabID }), !tab.isInternalPage else {
            return nil
        }
        return delegate?.browserWindowController(
            self,
            didRequestOpenURLInProfileContainer: tab.url,
            profile: profile
        )
    }

    /// Opens `tabID`'s URL in a true side-by-side CEF Split View powered by the isolated `SidePanelController`.
    @discardableResult
    public func openTabInSplitView(tabID: UUID) -> Bool {
        guard let tab = tabManager.tabs.first(where: { $0.id == tabID }), !tab.isInternalPage else {
            return false
        }
        sidePanelController.showWebPanel(animated: true)
        let opened = (try? sidePanelController.open(url: tab.url, layoutMode: .expanded, animated: true)) != nil
        toolbarView.setSidePanelActive(sidePanelController.isVisible)
        webContentContainer.notifySidePanelLayoutDidChange()
        return opened
    }

    /// Collapses/closes the active side-by-side Split View panel cleanly.
    public func closeSplitViewForTab() {
        sidePanelController.close(animated: true)
        toolbarView.setSidePanelActive(sidePanelController.isVisible)
        webContentContainer.notifySidePanelLayoutDidChange()
    }

    /// Returns whether `rawURL` is currently saved in the user's Reading List folder.
    public func isTabInReadingList(url rawURL: String) -> Bool {
        guard let safe = MigrationURLSanitizer.sanitize(rawURL) else { return false }
        let key = MigrationURLSanitizer.normalizedKey(for: safe)
        let readingListName = Self.readingListFolderPath.first?.lowercased() ?? "閱讀清單"
        return bookmarkHistoryStore.bookmarksBarSnapshot().bookmarks.contains { bm in
            MigrationURLSanitizer.normalizedKey(for: bm.url) == key
                && bm.folderPath.contains { $0.lowercased() == readingListName }
        }
    }

    /// Adds or removes `tabID` in the persistent Reading List folder (`["閱讀清單"]`).
    @discardableResult
    public func toggleTabInReadingList(tabID: UUID) -> Bool {
        guard let tab = tabManager.tabs.first(where: { $0.id == tabID }),
              !tab.isInternalPage,
              let safeURL = MigrationURLSanitizer.sanitize(tab.url)
        else {
            return false
        }
        if isTabInReadingList(url: safeURL) {
            _ = try? bookmarkHistoryStore.removeBookmark(url: safeURL)
            BookmarkHistoryBroadcast.postDidChange(
                center: notificationCenter,
                sourceStoreID: bookmarkHistoryStore.storeIdentity
            )
            bookmarksBarView.refreshIfNeeded(from: bookmarkHistoryStore)
            syncToolbarWithActiveTab()
            return false
        }
        _ = try? bookmarkHistoryStore.addFolder(path: Self.readingListFolderPath)
        _ = try? bookmarkHistoryStore.addBookmark(
            url: safeURL,
            title: tab.title,
            folderPath: Self.readingListFolderPath,
            sourceBrowser: .brave,
            faviconURL: tab.faviconURL,
            isIconOnly: false
        )
        BookmarkHistoryBroadcast.postDidChange(
            center: notificationCenter,
            sourceStoreID: bookmarkHistoryStore.storeIdentity
        )
        bookmarksBarView.refreshIfNeeded(from: bookmarkHistoryStore)
        syncToolbarWithActiveTab()
        return true
    }

    /// Bookmarks every open HTTP(S) tab in this window into a dedicated folder inside `BookmarkHistoryStore`.
    /// Returns the number of tabs saved.
    @discardableResult
    public func bookmarkAllOpenTabs(
        folderName explicitFolderName: String? = nil,
        promptForFolderName: Bool = false
    ) -> Int {
        let validTabs = tabManager.tabs.compactMap { tab -> (url: String, title: String, favicon: String?)? in
            guard !tab.isInternalPage, let safe = MigrationURLSanitizer.sanitize(tab.url) else {
                return nil
            }
            return (url: safe, title: tab.title, favicon: tab.faviconURL)
        }
        guard !validTabs.isEmpty else { return 0 }

        let defaultFolderName: String = {
            let formatter = DateFormatter()
            formatter.dateFormat = "yyyy-MM-dd HH:mm"
            return "所有分頁 (\(formatter.string(from: Date())))"
        }()

        var resolvedFolderName = explicitFolderName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if resolvedFolderName.isEmpty && promptForFolderName {
            let alert = NSAlert()
            alert.messageText = "將所有分頁加入書籤"
            alert.informativeText = "將目前視窗中的 \(validTabs.count) 個分頁儲存至新書籤資料夾："
            alert.addButton(withTitle: "儲存")
            alert.addButton(withTitle: "取消")
            let input = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
            input.stringValue = defaultFolderName
            alert.accessoryView = input
            let response = alert.runModal()
            guard response == .alertFirstButtonReturn else { return 0 }
            resolvedFolderName = input.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if resolvedFolderName.isEmpty {
            resolvedFolderName = defaultFolderName
        }

        let folderPath = [BookmarkBarTreeBuilder.defaultBookmarksBarRootName, resolvedFolderName]
        _ = try? bookmarkHistoryStore.addFolder(path: folderPath)
        var savedCount = 0
        for item in validTabs {
            if (try? bookmarkHistoryStore.addBookmark(
                url: item.url,
                title: item.title,
                folderPath: folderPath,
                sourceBrowser: .brave,
                faviconURL: item.favicon,
                isIconOnly: false
            )) != nil {
                savedCount += 1
            }
        }
        BookmarkHistoryBroadcast.postDidChange(
            center: notificationCenter,
            sourceStoreID: bookmarkHistoryStore.storeIdentity
        )
        bookmarksBarView.refreshIfNeeded(from: bookmarkHistoryStore)
        syncToolbarWithActiveTab()
        return savedCount
    }

    private func promptRenameTabGroup(groupID: UUID) {
        guard let group = tabManager.tabGroups.first(where: { $0.id == groupID }) else { return }
        guard window?.isVisible == true else { return }
        let alert = NSAlert()
        alert.messageText = "重新命名分頁群組"
        alert.informativeText = "請輸入新的群組名稱："
        alert.addButton(withTitle: "確定")
        alert.addButton(withTitle: "取消")
        let input = NSTextField(frame: NSRect(x: 0, y: 0, width: 240, height: 24))
        input.stringValue = group.name
        alert.accessoryView = input
        if alert.runModal() == .alertFirstButtonReturn {
            let newName = input.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if !newName.isEmpty {
                _ = tabManager.renameTabGroup(id: groupID, name: newName)
            }
        }
    }

    private func shareTab(tabID: UUID) {
        guard let tab = tabManager.tabs.first(where: { $0.id == tabID }),
              let url = URL(string: tab.url)
        else {
            return
        }
        let anchor: NSView = useVerticalTabs ? verticalTabSidebarView : tabStripView
        guard anchor.window != nil else { return }
        let picker = NSSharingServicePicker(items: [url])
        picker.show(relativeTo: anchor.bounds, of: anchor, preferredEdge: .minY)
    }

    // MARK: - UnifiedToolbarViewDelegate

    public func toolbarDidRequestBack(_ toolbar: UnifiedToolbarView) {
        toolbar.commitOrEndAddressEditing()
        tabManager.goBackActiveTab()
    }

    public func toolbarDidRequestForward(_ toolbar: UnifiedToolbarView) {
        toolbar.commitOrEndAddressEditing()
        tabManager.goForwardActiveTab()
    }

    public func toolbarDidRequestReload(_ toolbar: UnifiedToolbarView) {
        toolbar.commitOrEndAddressEditing()
        tabManager.reloadActiveTab()
    }

    public func toolbarDidRequestStopLoading(_ toolbar: UnifiedToolbarView) {
        tabManager.stopLoadingActiveTab()
    }

    public func toolbarDidClickHome(_ toolbar: UnifiedToolbarView) {
        let targetURL: String
        switch homeButtonDestination {
        case .newTab:
            targetURL = AddressBarInputResolver.defaultHomeURL
        case .customURL:
            let trimmed = homeButtonCustomURL.trimmingCharacters(in: .whitespacesAndNewlines)
            targetURL = trimmed.isEmpty
                ? AddressBarInputResolver.defaultHomeURL
                : AddressBarInputResolver.resolve(trimmed, extendedSearchEngine: tabManager.defaultExtendedSearchEngine)
        }
        toolbar.commitOrEndAddressEditing(syncURL: targetURL)
        tabManager.navigateActiveTab(to: targetURL)
    }

    public func toolbarDidClickBookmarkButton(_ toolbar: UnifiedToolbarView) {
        prismBookmarkCurrentPage(toolbar)
    }

    public func toolbar(_ toolbar: UnifiedToolbarView, didSubmitAddressInput input: String) {
        omniboxQueryGeneration &+= 1
        omniboxSuggestionsTask?.cancel()
        omniboxSuggestionsTask = nil

        var resolved = searchAndOmniboxApplier.resolveNavigationInput(input, isIncognito: isIncognito)
        let httpsDecision = shieldsPolicyApplier.evaluateHttpsUpgrade(for: resolved)
        if httpsDecision.action == .upgrade, let upgraded = httpsDecision.upgradedURL {
            resolved = upgraded
        }
        toolbar.commitOrEndAddressEditing(syncURL: resolved)
        tabManager.navigateActiveTab(to: resolved)
        if !webContentContainer.isShowingInternalPage {
            webContentContainer.focusActiveTabView()
        }
    }

    public func toolbar(_ toolbar: UnifiedToolbarView, didChangeAddressDraft draft: String) {
        omniboxQueryGeneration &+= 1
        let generation = omniboxQueryGeneration
        omniboxSuggestionsTask?.cancel()
        omniboxSuggestionsTask = nil

        guard searchAndOmniboxApplier.showOmniboxSuggestions else {
            toolbar.updateOmniboxSuggestions([], show: false)
            return
        }
        let trimmed = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            toolbar.updateOmniboxSuggestions([], show: false)
            return
        }

        let openTabs = tabManager.tabs.map { (id: $0.id, title: $0.title, url: $0.url) }
        let store = bookmarkHistoryStore
        let applier = searchAndOmniboxApplier
        let incognito = isIncognito

        omniboxSuggestionsTask = Task { @MainActor [weak self, weak toolbar] in
            // Short 18ms coalescing window absorbs rapid key bursts without perceivable lag,
            // while executing the entire history/bookmark scan off the main thread.
            try? await Task.sleep(nanoseconds: 18_000_000)
            guard !Task.isCancelled,
                  let self,
                  self.omniboxQueryGeneration == generation
            else {
                return
            }

            let items = await applier.suggestionsAsync(
                for: trimmed,
                store: store,
                openTabs: openTabs,
                isIncognito: incognito,
                limit: 6
            )
            guard !Task.isCancelled,
                  self.omniboxQueryGeneration == generation,
                  let toolbar,
                  toolbar.isAddressFieldFocused
            else {
                return
            }
            toolbar.updateOmniboxSuggestions(items, show: true)
        }
    }

    public func toolbar(_ toolbar: UnifiedToolbarView, didSelectOmniboxSuggestion item: OmniboxSuggestionItem) {
        omniboxQueryGeneration &+= 1
        omniboxSuggestionsTask?.cancel()
        omniboxSuggestionsTask = nil

        if item.kind == .openTab, let tabID = item.tabID {
            toolbar.commitOrEndAddressEditing()
            _ = tabManager.selectTab(id: tabID)
            return
        }
        toolbar.commitOrEndAddressEditing(syncURL: item.url)
        tabManager.navigateActiveTab(to: item.url)
        if !webContentContainer.isShowingInternalPage {
            webContentContainer.focusActiveTabView()
        }
    }

    public func toolbar(_ toolbar: UnifiedToolbarView, didChangeAddressBarFocus focused: Bool) {
        if focused {
            webContentContainer.unfocusActiveTabView()
            // Warm up the versioned Omnibox search index off-main-thread as soon as the user focuses the address bar.
            searchAndOmniboxApplier.prewarmIndexInBackground(
                store: bookmarkHistoryStore,
                isIncognito: isIncognito
            )
        } else {
            omniboxQueryGeneration &+= 1
            omniboxSuggestionsTask?.cancel()
            omniboxSuggestionsTask = nil
            toolbar.dismissOmniboxSuggestions()
        }
    }

    // MARK: - WIRE-B: 8 Real Settings Appliers Integration

    private func configureAllSettingsAppliers(
        hibernationCoordinator: TabHibernationCoordinator?,
        applyInitialPreferences: Bool
    ) {
        // 1. Typography & Zoom Applier
        typographyAndZoomApplier.onApplyCefFontPreferences = { [weak self] defaultPt, minPt, family in
            guard let self else { return }
            self.applyFontSizes(defaultFontSizePt: defaultPt, minimumFontSizePt: minPt)
            Self.applyCefFontFamilies(for: family)
        }
        typographyAndZoomApplier.onInjectCSSAcrossLiveTabs = { [weak self] css in
            guard let self else { return }
            let script = TypographyAndZoomApplier.buildStyleInjectionJavaScript(css: css)
            self.injectScriptAcrossLiveTabs(script, origin: "prism://typography")
        }
        typographyAndZoomApplier.onApplyZoomPercentAcrossLiveTabs = { [weak self] zoomPercent in
            self?.applyDefaultPageZoomPercent(zoomPercent)
        }

        // 2. Startup & Chrome Applier
        startupAndChromeApplier.hooks = StartupAndChromeApplier.ChromeHooks(
            onApplyThemeMode: { [weak self] mode in
                guard let self, !self.isIncognito else { return }
                self.window?.appearance = mode.nsAppearance
            },
            onApplyHomeButtonDestination: { [weak self] destination, customURL in
                guard let self else { return }
                self.homeButtonDestination = destination
                self.homeButtonCustomURL = customURL
            },
            onApplyBookmarksBarDisplayMode: { [weak self] mode in
                guard let self else { return }
                self.bookmarksBarDisplayMode = mode
                self.applyEffectiveBookmarksBarVisibility(animated: true)
            },
            onApplySidePanelPreferences: { [weak self] _, position in
                self?.applySidePanelPosition(position)
            },
            onApplyShowTabSearchButton: { [weak self] visible in
                self?.tabStripView.isTabSearchButtonVisible = visible
            },
            onApplyShowHomeButton: { [weak self] visible in
                self?.toolbarView.setHomeButtonVisible(visible)
            },
            onApplyShowAllBookmarksButton: { [weak self] visible in
                guard let self else { return }
                self.showAllBookmarksButton = visible
                self.bookmarksBarView.setAllBookmarksButtonVisible(visible)
            },
            onApplyToolbarButtonsVisibility: { [weak self] showAi, showRecorder in
                guard let self else { return }
                self.toolbarView.setAiToolboxButtonVisible(showAi)
                self.toolbarView.setWorkflowRecorderButtonVisible(showRecorder)
            }
        )

        // 3. Content & Permissions Applier
        contentAndPermissionsApplier.onApplyCefPreferences = { batch in
            for (key, intVal) in batch.intPreferences {
                Self.setCefPrefInt(key: key, value: Int32(intVal))
            }
            for (key, boolVal) in batch.boolPreferences {
                Self.setCefPrefBool(key: key, value: boolVal)
            }
        }
        contentAndPermissionsApplier.onAutoplayPolicyChanged = { [weak self] _, script in
            guard let self, !script.isEmpty else { return }
            self.injectScriptAcrossLiveTabs(script, origin: "prism://autoplay-guard")
        }

        // 4. Shields Policy Applier
        shieldsPolicyApplier.onCefPreferencesChanged = { prefs in
            for (key, intVal) in prefs.asPreferenceDictionary {
                Self.setCefPrefInt(key: key, value: Int32(intVal))
            }
        }
        shieldsPolicyApplier.onFingerprintingScriptChanged = { [weak self] script in
            guard let self, !script.isEmpty else { return }
            self.injectScriptAcrossLiveTabs(script, origin: "prism://fingerprint-guard")
        }

        // 5. Privacy & Clear Browsing Data Applier
        privacyAndClearDataApplier.onApplyCefPrivacyPreferences = { batch in
            for (key, boolVal) in batch.boolPreferences {
                Self.setCefPrefBool(key: key, value: boolVal)
            }
            for (key, strVal) in batch.stringPreferences {
                Self.setCefPrefString(key: key, value: strVal)
            }
        }
        privacyAndClearDataApplier.onApplyGlobalPrivacyControlScript = { [weak self] script in
            guard let self, !script.isEmpty else { return }
            self.injectScriptAcrossLiveTabs(script, origin: "prism://gpc")
        }
        privacyAndClearDataApplier.onClearHistorySince = { [weak self] cutoff in
            guard let self else { return 0 }
            let count = (try? self.bookmarkHistoryStore.clearHistory(since: cutoff)) ?? 0
            if !self.isIncognito {
                if let cutoff {
                    _ = self.browsingMemoryStore.deleteMemories(since: cutoff)
                } else {
                    _ = self.browsingMemoryStore.clearAllMemories()
                }
                self.refreshActiveTabMemoryHints()
            }
            BookmarkHistoryBroadcast.postDidChange(center: self.notificationCenter)
            if self.tabManager.activeTab?.isHistoryPage == true {
                self.syncActiveTabInternalPage()
            }
            return count
        }
        privacyAndClearDataApplier.onClearCookiesAndCacheSince = { cutoff, clearCookies, clearCache in
            let sinceMs: Int64 = cutoff.map { Int64($0.timeIntervalSince1970 * 1000.0) } ?? 0
            prism_cef_runtime_clear_browsing_data_since(clearCookies, clearCache, sinceMs)
            return (clearedCookies: clearCookies, clearedCache: clearCache)
        }
        privacyAndClearDataApplier.onClearDownloadsSince = { [weak self] _ in
            guard let self else { return 0 }
            let before = self.downloadManager.downloads.count
            self.downloadManager.clearCompletedDownloads()
            return max(0, before - self.downloadManager.downloads.count)
        }
        privacyAndClearDataApplier.startObserving()

        // 6. Search & Omnibox Applier
        searchAndOmniboxApplier.onShowOmniboxSuggestionsChanged = { [weak self] enabled in
            if !enabled {
                self?.toolbarView.updateOmniboxSuggestions([], show: false)
            }
        }
        searchAndOmniboxApplier.onSearchEnginesChanged = { [weak self] normal, privateEngine in
            guard let self else { return }
            let active = self.isIncognito ? privateEngine : normal
            self.tabManager.defaultExtendedSearchEngine = active
            if let legacy = active.legacyPreference {
                self.tabManager.defaultSearchEngine = legacy
            }
        }

        // 7. Language, Download & Autofill Applier (auto-disables Chromium password prompt when Bitwarden etc. active)
        languageDownloadAutofillApplier.onApplyAcceptLanguages = { csv in
            csv.withCString { cStr in
                prism_cef_runtime_set_accept_languages(cStr)
            }
        }
        languageDownloadAutofillApplier.onApplyCefAutofillPreferences = { prefs in
            for (key, boolVal) in prefs.boolPreferences {
                Self.setCefPrefBool(key: key, value: boolVal)
            }
            for (key, boolVal) in prefs.incognitoBoolPreferences {
                Self.setCefIncognitoPrefBool(key: key, value: boolVal)
            }
        }

        // 8. Accessibility & System Applier
        accessibilityAndSystemApplier.bind(hibernationCoordinator: hibernationCoordinator)
        accessibilityAndSystemApplier.onApplyAccessibilityCSS = { [weak self] _, script in
            guard let self, !script.isEmpty else { return }
            self.injectScriptAcrossLiveTabs(script, origin: "prism://accessibility")
        }
        accessibilityAndSystemApplier.onApplyMinimumFontSize = { [weak self] minPt in
            guard let self else { return }
            self.applyFontSizes(defaultFontSizePt: self.defaultFontSizePt, minimumFontSizePt: minPt)
        }
        accessibilityAndSystemApplier.startObserving()

        if applyInitialPreferences {
            typographyAndZoomApplier.applyCurrentPreferences()
            contentAndPermissionsApplier.applyCurrentPreferences()
            let shieldsPrefs = shieldsPolicyApplier.buildCefShieldsPreferencesStruct()
            for (key, intVal) in shieldsPrefs.asPreferenceDictionary {
                Self.setCefPrefInt(key: key, value: Int32(intVal))
            }
            _ = privacyAndClearDataApplier.applyCurrentPreferences()
            languageDownloadAutofillApplier.applyAllFromPreferences()
            accessibilityAndSystemApplier.applyAllCurrentPreferences()
        }
    }

    private func applySettingsPageInjectionsIfNeeded(for tab: TabItem) {
        guard !tab.isInternalPage,
              !tab.isLoading,
              let handle = tab.cefHost,
              let parsed = URL(string: tab.url),
              let scheme = parsed.scheme?.lowercased(),
              scheme == "http" || scheme == "https"
        else {
            return
        }

        let previous = lastSettingsInjectedByTabID[tab.id]
        let needsInject = (previous == nil)
            || (previous?.url != tab.url)
            || (tab.loadEndCount > (previous?.loadEndCount ?? -1))
        guard needsInject else { return }
        lastSettingsInjectedByTabID[tab.id] = (url: tab.url, loadEndCount: tab.loadEndCount)

        let typographyCSS = typographyAndZoomApplier.currentWebpageTypographyCSS()
        let typographyScript = TypographyAndZoomApplier.buildStyleInjectionJavaScript(css: typographyCSS)
        if !typographyScript.isEmpty {
            Self.injectScript(typographyScript, origin: "prism://typography", into: handle)
        }

        let autoplayScript = contentAndPermissionsApplier.buildActiveAutoplayGuardScript()
        if !autoplayScript.isEmpty {
            Self.injectScript(autoplayScript, origin: "prism://autoplay-guard", into: handle)
        }

        let fpScript = shieldsPolicyApplier.buildCurrentFingerprintingProtectionScript()
        if !fpScript.isEmpty {
            Self.injectScript(fpScript, origin: "prism://fingerprint-guard", into: handle)
        }

        let gpcScript = privacyAndClearDataApplier.buildGlobalPrivacyControlScript()
        if !gpcScript.isEmpty {
            Self.injectScript(gpcScript, origin: "prism://gpc", into: handle)
        }

        let a11yScript = accessibilityAndSystemApplier.buildAccessibilityInjectionScript()
        if !a11yScript.isEmpty {
            Self.injectScript(a11yScript, origin: "prism://accessibility", into: handle)
        }
    }

    private static func isWebpageURL(_ rawURL: String) -> Bool {
        guard let scheme = URL(string: rawURL)?.scheme?.lowercased() else {
            return false
        }
        return scheme == "http" || scheme == "https"
    }

    private func injectScriptAcrossLiveTabs(_ script: String, origin: String) {
        guard !script.isEmpty else { return }
        for tab in tabManager.tabs where !tab.isInternalPage && Self.isWebpageURL(tab.url) {
            guard let handle = tab.cefHost else { continue }
            Self.injectScript(script, origin: origin, into: handle)
        }
    }

    private static func injectScript(_ script: String, origin: String, into handle: OpaquePointer) {
        script.withCString { scriptPtr in
            origin.withCString { originPtr in
                _ = prism_cef_host_inject_user_script(handle, scriptPtr, originPtr)
            }
        }
    }

    private static func setCefPrefBool(key: String, value: Bool) {
        key.withCString { keyPtr in
            _ = prism_cef_runtime_set_pref_bool(keyPtr, value)
        }
    }

    private static func setCefIncognitoPrefBool(key: String, value: Bool) {
        key.withCString { keyPtr in
            _ = prism_cef_runtime_set_incognito_pref_bool(keyPtr, value)
        }
    }

    private static func setCefPrefInt(key: String, value: Int32) {
        key.withCString { keyPtr in
            _ = prism_cef_runtime_set_pref_int(keyPtr, value)
        }
    }

    private static func setCefPrefString(key: String, value: String) {
        key.withCString { keyPtr in
            value.withCString { valPtr in
                _ = prism_cef_runtime_set_pref_string(keyPtr, valPtr)
            }
        }
    }

    private static func applyCefFontFamilies(for family: DefaultFontFamily) {
        let standard: String
        let serif: String
        let sans: String
        let fixed: String
        switch family {
        case .system:
            standard = ""
            serif = ""
            sans = ""
            fixed = "SF Mono"
        case .pingFangTC:
            standard = "PingFang TC"
            serif = "Songti TC"
            sans = "PingFang TC"
            fixed = "SF Mono"
        case .helveticaNeue:
            standard = "Helvetica Neue"
            serif = "Georgia"
            sans = "Helvetica Neue"
            fixed = "SF Mono"
        case .georgia:
            standard = "Georgia"
            serif = "Georgia"
            sans = "Helvetica Neue"
            fixed = "SF Mono"
        case .timesNewRoman:
            standard = "Times New Roman"
            serif = "Times New Roman"
            sans = "Helvetica Neue"
            fixed = "SF Mono"
        case .sfMono:
            standard = "SF Mono"
            serif = "Georgia"
            sans = "Helvetica Neue"
            fixed = "SF Mono"
        }
        standard.withCString { stdPtr in
            serif.withCString { serPtr in
                sans.withCString { sansPtr in
                    fixed.withCString { fixPtr in
                        _ = prism_cef_runtime_set_font_families(stdPtr, serPtr, sansPtr, fixPtr)
                    }
                }
            }
        }
    }

    // MARK: - WIRE-B: Embedded Chromium DevTools & Device Emulation Toolbar

    private func configureDevToolsAndDeviceEmulation() {
        devToolsPanelController.hostBridge = DevToolsHostBridge(
            openEmbeddedDevTools: { [weak self] containerView, rect, inspectPoint in
                guard let self,
                      let activeTab = self.tabManager.activeTab,
                      !activeTab.isInternalPage,
                      let handle = activeTab.cefHost
                else {
                    return false
                }
                self.devToolsOwnerTabID = activeTab.id
                let containerPtr = Unmanaged.passUnretained(containerView).toOpaque()
                let width = max(1, Int32(rect.width.rounded()))
                let height = max(1, Int32(rect.height.rounded()))
                let inspectX: Int32 = inspectPoint.map { Int32($0.x.rounded()) } ?? -1
                let inspectY: Int32 = inspectPoint.map { Int32($0.y.rounded()) } ?? -1
                return prism_cef_host_open_embedded_devtools(
                    handle,
                    containerPtr,
                    width,
                    height,
                    inspectX,
                    inspectY
                )
            },
            resizeEmbeddedDevTools: { [weak self] size in
                guard let self,
                      let handle = self.resolveDevToolsTargetCefHost()
                else {
                    return
                }
                prism_cef_host_resize_embedded_devtools(
                    handle,
                    max(1, Int32(size.width.rounded())),
                    max(1, Int32(size.height.rounded()))
                )
            },
            closeEmbeddedDevTools: { [weak self] in
                guard let self else { return }
                if let handle = self.resolveDevToolsTargetCefHost() {
                    prism_cef_host_close_embedded_devtools(handle)
                }
                self.devToolsOwnerTabID = nil
            },
            focusPanel: { [weak self] panel in
                guard let self,
                      let activeTab = self.tabManager.activeTab,
                      !activeTab.isInternalPage
                else {
                    return
                }
                if panel == .console {
                    _ = activeTab.sendDevToolsMethod("Runtime.enable", paramsJSON: nil)
                }
            }
        )

        devToolsPanelController.onLayoutDidChange = { [weak self] in
            self?.webContentContainer.notifyDevToolsLayoutDidChange()
        }
        devToolsPanelController.onDeviceToolbarToggled = { [weak self] active in
            self?.setDeviceEmulationToolbarVisible(active)
        }
        devToolsPanelController.onOpenStateChanged = { [weak self] isOpen in
            guard let self else { return }
            if !isOpen && self.webContentContainer.isDeviceEmulationActive {
                self.setDeviceEmulationToolbarVisible(false)
            }
            self.webContentContainer.notifyDevToolsLayoutDidChange()
        }

        webContentContainer.attachDevToolsPanelController(devToolsPanelController)

        webContentContainer.deviceEmulationToolbar.onEmulationStateChanged = { [weak self] state in
            guard let self else { return }
            self.webContentContainer.updateDeviceEmulationState(state)
            self.dispatchDeviceEmulationCDPCommands(for: state)
        }
        webContentContainer.deviceEmulationToolbar.onCloseRequested = { [weak self] in
            self?.setDeviceEmulationToolbarVisible(false)
        }
    }

    private func resolveDevToolsTargetCefHost() -> OpaquePointer? {
        if let ownerID = devToolsOwnerTabID,
           let ownerTab = tabManager.tabs.first(where: { $0.id == ownerID }),
           let handle = ownerTab.cefHost
        {
            return handle
        }
        if let activeTab = tabManager.activeTab, !activeTab.isInternalPage {
            return activeTab.cefHost
        }
        return nil
    }

    /// Opens embedded Chromium DevTools for the active web tab, optionally targeting `(x, y)` or a panel.
    public func openEmbeddedDevTools(
        inspectPoint: CGPoint? = nil,
        initialPanel: DevToolsInitialPanel? = nil
    ) {
        guard let activeTab = tabManager.activeTab, !activeTab.isInternalPage else { return }
        devToolsOwnerTabID = activeTab.id
        _ = devToolsPanelController.open(inspectPoint: inspectPoint, initialPanel: initialPanel)
        webContentContainer.notifyDevToolsLayoutDidChange()
    }

    /// Toggles embedded Chromium DevTools for the active web tab.
    public func toggleEmbeddedDevTools(initialPanel: DevToolsInitialPanel? = nil) {
        if devToolsPanelController.isOpen {
            closeEmbeddedDevToolsAndDeviceMode()
        } else {
            openEmbeddedDevTools(inspectPoint: nil, initialPanel: initialPanel)
        }
    }

    /// Toggles the 34pt native Device Emulation toolbar and CDP mobile viewport emulation.
    public func toggleDeviceEmulationToolbar() {
        let nextVisible = !webContentContainer.isDeviceEmulationActive
        setDeviceEmulationToolbarVisible(nextVisible)
    }

    private func setDeviceEmulationToolbarVisible(_ visible: Bool) {
        devToolsPanelController.setDeviceToolbarActive(visible)
        if visible {
            var state = webContentContainer.deviceEmulationToolbar.state
            state.isEnabled = true
            webContentContainer.deviceEmulationToolbar.applyState(state, notify: false)
            webContentContainer.setDeviceEmulationActive(true, state: state)
            dispatchDeviceEmulationCDPCommands(for: state)
        } else {
            webContentContainer.setDeviceEmulationActive(false)
            dispatchDeviceEmulationDisableCDPCommands()
        }
    }

    private func dispatchDeviceEmulationCDPCommands(for state: DeviceEmulationState) {
        guard let activeTab = tabManager.activeTab, !activeTab.isInternalPage else { return }
        for cmd in DeviceEmulationCDPCommandBuilder.commands(for: state) {
            _ = activeTab.sendDevToolsMethod(cmd.method, paramsJSON: cmd.paramsJSON)
        }
    }

    private func dispatchDeviceEmulationDisableCDPCommands() {
        guard let activeTab = tabManager.activeTab, !activeTab.isInternalPage else { return }
        for cmd in DeviceEmulationCDPCommandBuilder.disableCommands() {
            _ = activeTab.sendDevToolsMethod(cmd.method, paramsJSON: cmd.paramsJSON)
        }
    }

    private func closeEmbeddedDevToolsAndDeviceMode() {
        if webContentContainer.isDeviceEmulationActive {
            setDeviceEmulationToolbarVisible(false)
        }
        if devToolsPanelController.isOpen {
            devToolsPanelController.close()
        } else if let handle = resolveDevToolsTargetCefHost() {
            prism_cef_host_close_embedded_devtools(handle)
        }
        devToolsOwnerTabID = nil
        webContentContainer.notifyDevToolsLayoutDidChange()
    }

    // MARK: - WIRE-B: Brave-Style Native Webpage Context Menu & Page QR Code

    private func handleTabContextMenuRequest(
        tab: TabItem,
        menuToken: UInt64,
        payloadJSON: String
    ) {
        guard !tab.isInternalPage,
              let hostView = tab.hostView,
              let data = payloadJSON.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data, options: []) as? [String: Any]
        else {
            prism_cef_context_menu_cancel(menuToken)
            return
        }

        let cefX = CGFloat((json["x"] as? NSNumber)?.doubleValue ?? 0)
        let cefY = CGFloat((json["y"] as? NSNumber)?.doubleValue ?? 0)
        let rawPageURL = (json["page_url"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? tab.url
        let rawPageTitle = (json["page_title"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? tab.title
        let rawLinkURL = (json["link_url"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let hasImageContents = (json["has_image_contents"] as? Bool) ?? false
        let rawMediaURL = (json["media_source_url"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let mediaSourceURL = hasImageContents ? rawMediaURL : nil
        let selectionText = (json["selection_text"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let isEditable = (json["is_editable"] as? Bool) ?? false
        let canGoBack = (json["can_go_back"] as? Bool) ?? tab.canGoBack
        let canGoForward = (json["can_go_forward"] as? Bool) ?? tab.canGoForward

        var extensionItems: [PrismExtensionContextMenuItem] = []
        if let rawExtObj = json["extension_items"],
           let extData = try? JSONSerialization.data(withJSONObject: rawExtObj, options: []),
           let extJSON = String(data: extData, encoding: .utf8)
        {
            extensionItems = PrismExtensionContextMenuItem.decodeJSON(extJSON)
        }

        let appKitPoint = NSPoint(
            x: cefX,
            y: hostView.isFlipped ? cefY : max(0, hostView.bounds.height - cefY)
        )
        let request = PrismPageContextMenuRequest(
            pointInView: CGPoint(x: cefX, y: cefY),
            pageURL: rawPageURL,
            pageTitle: rawPageTitle,
            linkURL: rawLinkURL,
            mediaSourceURL: mediaSourceURL,
            selectionText: selectionText,
            isEditable: isEditable,
            canGoBack: canGoBack,
            canGoForward: canGoForward,
            extensionItems: extensionItems,
            searchEngineName: searchAndOmniboxApplier.activeSearchEngine(isIncognito: isIncognito).displayName
        )

        var didResolveToken = false
        let cancelTokenIfNeeded: @MainActor () -> Void = {
            guard !didResolveToken else { return }
            didResolveToken = true
            prism_cef_context_menu_cancel(menuToken)
        }

        let actions = PrismPageContextMenuActions(
            onGoBack: { [weak self] in
                cancelTokenIfNeeded()
                self?.prismGoBack(nil)
            },
            onGoForward: { [weak self] in
                cancelTokenIfNeeded()
                self?.prismGoForward(nil)
            },
            onReload: { [weak self] in
                cancelTokenIfNeeded()
                self?.prismReloadPage(nil)
            },
            onSavePageAs: { [weak self] in
                cancelTokenIfNeeded()
                self?.prismSavePageAs(nil)
            },
            onPrint: { [weak self] in
                cancelTokenIfNeeded()
                self?.prismPrintPage(nil)
            },
            onCopyPageLink: { url in
                cancelTokenIfNeeded()
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(url, forType: .string)
            },
            onCreateQRCode: { [weak self, weak hostView] url, title in
                cancelTokenIfNeeded()
                guard let self, let anchor = hostView else { return }
                self.pageQRCodePopoverController.present(
                    forURL: url,
                    pageTitle: title,
                    relativeTo: anchor,
                    at: appKitPoint
                )
            },
            onTranslatePage: { [weak self] pageURL, targetLanguage in
                cancelTokenIfNeeded()
                self?.translatePageWithOraAI(pageURL: pageURL, targetLanguage: targetLanguage)
            },
            onViewPageSource: { [weak self] pageURL in
                cancelTokenIfNeeded()
                guard let self else { return }
                if let viewSourceURL = ViewSourceURLHelper.makeViewSourceURL(for: pageURL) {
                    self.tabManager.createTab(url: viewSourceURL, select: true)
                } else {
                    self.prismViewPageSource(nil)
                }
            },
            onInspectElement: { [weak self] inspectPt in
                cancelTokenIfNeeded()
                self?.openEmbeddedDevTools(inspectPoint: inspectPt, initialPanel: .elements)
            },
            onExecuteExtensionCommand: { commandID in
                guard !didResolveToken else { return }
                didResolveToken = true
                _ = prism_cef_context_menu_execute_command(menuToken, commandID)
            },
            onOpenLinkInNewTab: { [weak self] link in
                cancelTokenIfNeeded()
                guard let safeURL = MigrationURLSanitizer.sanitize(link) else { return }
                self?.tabManager.createTab(url: safeURL, select: false)
            },
            onOpenLinkInNewWindow: { [weak self] link in
                cancelTokenIfNeeded()
                guard let self, let safeURL = MigrationURLSanitizer.sanitize(link) else { return }
                if let wm = self.delegate as? WindowManager {
                    _ = wm.openNewWindow(initialURL: safeURL, show: true)
                } else {
                    self.delegate?.browserWindowControllerDidRequestNewWindow(self)
                }
            },
            onOpenLinkInPrivateWindow: { [weak self] link in
                cancelTokenIfNeeded()
                guard let self, let safeURL = MigrationURLSanitizer.sanitize(link) else { return }
                if let wm = self.delegate as? WindowManager {
                    _ = wm.openNewIncognitoWindow(initialURL: safeURL, show: true)
                } else {
                    self.delegate?.browserWindowControllerDidRequestNewIncognitoWindow(self)
                }
            },
            onCopyLinkAddress: { link in
                cancelTokenIfNeeded()
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(link, forType: .string)
            },
            onOpenImageInNewTab: { [weak self] imageURL in
                cancelTokenIfNeeded()
                guard let safeURL = MigrationURLSanitizer.sanitize(imageURL) else { return }
                self?.tabManager.createTab(url: safeURL, select: true)
            },
            onSaveImageAs: { [weak self] imageURL in
                cancelTokenIfNeeded()
                guard let self, let safeURL = MigrationURLSanitizer.sanitize(imageURL) else { return }
                self.tabManager.createTab(url: safeURL, select: false)
            },
            onCopyImageAddress: { imageURL in
                cancelTokenIfNeeded()
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(imageURL, forType: .string)
            },
            onCopySelection: { text in
                cancelTokenIfNeeded()
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
            },
            onSearchSelection: { [weak self] query in
                cancelTokenIfNeeded()
                guard let self else { return }
                let searchURL = self.searchAndOmniboxApplier.resolveNavigationInput(
                    query,
                    isIncognito: self.isIncognito
                )
                self.tabManager.createTab(url: searchURL, select: true)
            },
            onAskOraAI: { [weak self] selection in
                cancelTokenIfNeeded()
                guard let self else { return }
                let oraView = self.ensureOraAISidebarView()
                self.sidePanelController.setCustomPanelView(oraView)
                self.sidePanelController.showOraAIPanel(animated: true)
                self.toolbarView.setSidePanelActive(self.sidePanelController.isVisible)
                self.webContentContainer.notifySidePanelLayoutDidChange()
                oraView.viewModel.inputText = selection
            },
            onUndo: {
                cancelTokenIfNeeded()
                NSApp?.sendAction(Selector(("undo:")), to: nil, from: nil)
            },
            onRedo: {
                cancelTokenIfNeeded()
                NSApp?.sendAction(Selector(("redo:")), to: nil, from: nil)
            },
            onCut: {
                cancelTokenIfNeeded()
                NSApp?.sendAction(#selector(NSText.cut(_:)), to: nil, from: nil)
            },
            onCopy: {
                cancelTokenIfNeeded()
                NSApp?.sendAction(#selector(NSText.copy(_:)), to: nil, from: nil)
            },
            onPaste: {
                cancelTokenIfNeeded()
                NSApp?.sendAction(#selector(NSText.paste(_:)), to: nil, from: nil)
            },
            onSelectAll: {
                cancelTokenIfNeeded()
                NSApp?.sendAction(#selector(NSText.selectAll(_:)), to: nil, from: nil)
            },
            onMenuDidCloseWithoutCommand: {
                cancelTokenIfNeeded()
            }
        )

        _ = pageContextMenuController.present(
            for: request,
            in: hostView,
            at: appKitPoint,
            actions: actions
        )
        // Guarantee CEF's `CefRunContextMenuCallback` is never left pending after menu dismissal.
        cancelTokenIfNeeded()
    }

    private func translatePageWithOraAI(pageURL: String, targetLanguage: PrismLanguage) {
        let oraView = ensureOraAISidebarView()
        let configStore = oraView.viewModel.configStore
        if !configStore.isProviderReady(configStore.settings.selectedProvider) {
            _ = openSettingsInTab(selecting: .oraAI)
            return
        }
        sidePanelController.setCustomPanelView(oraView)
        sidePanelController.showOraAIPanel(animated: true)
        toolbarView.setSidePanelActive(sidePanelController.isVisible)
        webContentContainer.notifySidePanelLayoutDidChange()
        let languageLabel: String
        switch targetLanguage {
        case .zhHant: languageLabel = "繁體中文"
        case .zhHans: languageLabel = "简体中文"
        case .english: languageLabel = "English"
        case .japanese: languageLabel = "日本語"
        }
        oraView.viewModel.inputText = "請將目前網頁（\(pageURL)）的核心內容翻譯成\(languageLabel)。"
        oraView.viewModel.sendCurrentInput()
    }

    private static func escapeHTMLText(_ raw: String) -> String {
        raw
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&#39;")
    }

    public func toolbar(_ toolbar: UnifiedToolbarView, didClickShieldsButton anchorView: NSView) {
        toggleShieldsPopover(relativeTo: anchorView)
    }

    public func toolbarDidClickGuardRelaxedBadge(_ toolbar: UnifiedToolbarView) {
        _ = openSettingsInTab(selecting: .security)
        delegate?.browserWindowController(self, didRequestSettingsTab: .security)
    }

    public func toolbarDidClickRemoteMcpStatusPill(_ toolbar: UnifiedToolbarView) {
        RemoteMcpTunnelController.shared.stopAndRevoke()
    }

    public func toolbar(_ toolbar: UnifiedToolbarView, didClickAiToolboxButton anchorView: NSView) {
        toggleAiResearchPopover(relativeTo: anchorView)
    }

    public func toolbar(_ toolbar: UnifiedToolbarView, didClickWorkflowRecorderButton anchorView: NSView) {
        toggleWorkflowRecorderPopover(relativeTo: anchorView)
    }

    public func toolbar(_ toolbar: UnifiedToolbarView, didClickMultiAiRelayButton anchorView: NSView) {
        // Option B: open the independent Multi-AI Relay sidebar slot on the 44px rail
        // so it stays persistently docked without covering webpage content.
        releaseAllCefFocus()
        sidePanelController.toggleMultiAiRelayPanel(animated: true)
    }

    public func toolbar(_ toolbar: UnifiedToolbarView, didClickExtensionsButton anchorView: NSView) {
        toggleExtensionsPopover(relativeTo: anchorView)
    }

    public func toolbar(
        _ toolbar: UnifiedToolbarView,
        didClickPinnedExtension record: ChromeExtensionRecord,
        anchorView: NSView
    ) {
        toggleExtensionPopup(for: record, anchorView: anchorView)
    }

    public func toolbar(
        _ toolbar: UnifiedToolbarView,
        didRequestUnpinExtension record: ChromeExtensionRecord
    ) {
        extensionManager.setPinnedToToolbar(false, forID: record.id)
        toolbarView.updatePinnedExtensions(extensionManager.pinnedExtensions)
    }

    public func toolbar(
        _ toolbar: UnifiedToolbarView,
        didRequestOpenExtensionOptions record: ChromeExtensionRecord
    ) {
        if let extURL = record.chromeExtensionURLString(relativePath: record.optionsPage) {
            tabManager.createTab(url: extURL, select: true)
        } else if let optionsFileURL = record.optionsFileURL {
            NSWorkspace.shared.open(optionsFileURL)
        }
    }

    public func toolbar(
        _ toolbar: UnifiedToolbarView,
        didRequestRemoveExtension record: ChromeExtensionRecord
    ) {
        if extensionPopupController.activeExtensionID == record.id {
            extensionPopupController.close()
        }
        extensionManager.removeExtension(id: record.id)
        toolbarView.updatePinnedExtensions(extensionManager.pinnedExtensions)
    }

    public func toolbarDidRequestManageExtensions(_ toolbar: UnifiedToolbarView) {
        prismOpenExtensionsSettings(toolbar)
    }

    public func toolbarDidClickSidePanelButton(_ toolbar: UnifiedToolbarView) {
        prismToggleSidePanel(toolbar)
    }

    public func toolbar(_ toolbar: UnifiedToolbarView, didClickProfileButton anchorView: NSView) {
        toggleProfileSwitcherPopover(relativeTo: anchorView)
    }

    public func toolbarDidClickMainMenu(_ toolbar: UnifiedToolbarView, anchorView: NSView) {
        if overflowMenuController.isShown {
            overflowMenuController.close()
            return
        }
        guard anchorView.window != nil else { return }
        overflowMenuController.present(
            relativeTo: anchorView.bounds,
            of: anchorView,
            preferredEdge: .minY,
            state: buildBraveOverflowMenuState(),
            actions: buildBraveOverflowMenuActions()
        )
    }

    public func toolbar(_ toolbar: UnifiedToolbarView, didClickMainMenuButton anchorView: NSView) {
        toolbarDidClickMainMenu(toolbar, anchorView: anchorView)
    }

    public func toolbarDidClickSettingsButton(_ toolbar: UnifiedToolbarView) {
        _ = openSettingsInTab(selecting: nil)
        delegate?.browserWindowController(self, didRequestSettingsTab: nil)
    }

    public func toolbarDidTriggerEmergencyCancel(_ toolbar: UnifiedToolbarView) {
        _ = handleEscapeKeyAction()
    }

    // MARK: - BookmarksBarViewDelegate

    public func bookmarksBarView(_ view: BookmarksBarView, didSelectBookmark bookmark: ImportedBookmark) {
        toolbarView.commitOrEndAddressEditing(syncURL: bookmark.url)
        tabManager.navigateActiveTab(to: bookmark.url)
        if !webContentContainer.isShowingInternalPage {
            webContentContainer.focusActiveTabView()
        }
    }

    public func bookmarksBarViewDidRequestImport(_ view: BookmarksBarView) {
        _ = openSettingsInTab(selecting: .migration)
        delegate?.browserWindowController(self, didRequestSettingsTab: .migration)
    }

    // MARK: - FindBarViewDelegate

    public func findBar(_ view: FindBarView, didSearch query: String, forward: Bool, findNext: Bool) {
        tabManager.findInActiveTab(query: query, forward: forward, matchCase: false, findNext: findNext)
    }

    public func findBarDidRequestClose(_ view: FindBarView) {
        _ = handleEscapeKeyAction()
    }
}

// MARK: - Pure Native Brave Tab Search Popover

private struct TabSearchItem: Identifiable, Equatable {
    let id: UUID
    let title: String
    let url: String
    let isSelected: Bool
    let isSettingsPage: Bool
    let isNewTabPage: Bool
}

@MainActor
private struct TabSearchPopoverView: View {
    @State private var items: [TabSearchItem]
    @State private var searchQuery: String = ""
    let onSelectTab: (UUID) -> Void
    let onCloseTab: (UUID) -> Void

    init(
        items: [TabSearchItem],
        onSelectTab: @escaping (UUID) -> Void,
        onCloseTab: @escaping (UUID) -> Void
    ) {
        self._items = State(initialValue: items)
        self.onSelectTab = onSelectTab
        self.onCloseTab = onCloseTab
    }

    private var filteredItems: [TabSearchItem] {
        let trimmed = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return items }
        return items.filter { item in
            item.title.localizedCaseInsensitiveContains(trimmed)
                || item.url.localizedCaseInsensitiveContains(trimmed)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(.secondary)

                NativeIMETextField(
                    "搜尋開啟的分頁…",
                    text: $searchQuery,
                    fontSize: 13,
                    autoFocus: true,
                    onSubmit: {
                        if let first = filteredItems.first {
                            onSelectTab(first.id)
                        }
                    }
                )
                .frame(height: 20)

                if !searchQuery.isEmpty {
                    Button {
                        searchQuery = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)

            Divider()

            if filteredItems.isEmpty {
                VStack(spacing: 6) {
                    Text("找不到符合的分頁")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, minHeight: 96)
            } else {
                ScrollView(.vertical, showsIndicators: true) {
                    LazyVStack(spacing: 2) {
                        ForEach(filteredItems) { item in
                            HStack(spacing: 9) {
                                Image(systemName: iconName(for: item))
                                    .font(.system(size: 12.5, weight: .medium))
                                    .foregroundStyle(item.isSelected ? Color.accentColor : .secondary)
                                    .frame(width: 16)

                                VStack(alignment: .leading, spacing: 2) {
                                    Text(item.title)
                                        .font(.system(size: 12.5, weight: item.isSelected ? .semibold : .regular))
                                        .lineLimit(1)
                                    Text(item.url)
                                        .font(.system(size: 11))
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }

                                Spacer(minLength: 6)

                                if item.isSelected {
                                    Image(systemName: "checkmark")
                                        .font(.system(size: 10.5, weight: .semibold))
                                        .foregroundStyle(Color.accentColor)
                                }

                                Button {
                                    items.removeAll { $0.id == item.id }
                                    onCloseTab(item.id)
                                } label: {
                                    Image(systemName: "xmark")
                                        .font(.system(size: 10, weight: .medium))
                                        .foregroundStyle(.secondary)
                                        .frame(width: 18, height: 18)
                                }
                                .buttonStyle(.plain)
                                .help("關閉分頁")
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 7)
                            .background(
                                RoundedRectangle(cornerRadius: 7, style: .continuous)
                                    .fill(item.isSelected ? Color.accentColor.opacity(0.12) : Color.clear)
                            )
                            .contentShape(Rectangle())
                            .onTapGesture {
                                onSelectTab(item.id)
                            }
                        }
                    }
                    .padding(6)
                }
                .frame(maxHeight: 300)
            }
        }
        .frame(width: 320)
    }

    private func iconName(for item: TabSearchItem) -> String {
        if item.isSettingsPage {
            return "gearshape"
        }
        if item.isNewTabPage {
            return "shield.lefthalf.filled"
        }
        return "globe"
    }
}

// MARK: - Settings Integration Slots (Ora AI / Chrome Extensions / Multi-Profile)

/// Shared builder providing the 3 concrete Settings integration slots consumed by both
/// in-tab `SettingsView` (`BrowserWindowController`) and standalone `SettingsWindowController`.
@MainActor
public enum PrismSettingsIntegrationSlots {
    public struct Slots {
        public let oraAI: () -> AnyView
        public let extensions: () -> AnyView
        public let profiles: () -> AnyView
    }

    public static func makeSlots(
        keychainStore: PrismKeychainStore,
        preferencesStore: UserDefaults?,
        profileManager: BrowserProfileManager,
        extensionManager: ChromeExtensionManager,
        settingsViewModel: SettingsViewModel? = nil,
        onOpenURL: @escaping @MainActor (String) -> Void,
        onOpenSettingsTab: @escaping @MainActor (SettingsTab) -> Void,
        onSwitchProfile: @escaping @MainActor (BrowserProfile) -> Void,
        onOpenGuestWindow: @escaping @MainActor () -> Void
    ) -> Slots {
        let oraAI: () -> AnyView = {
            if let vm = settingsViewModel {
                return AnyView(
                    LiveBoundOraAISettingsView(
                        viewModel: vm,
                        onOpenAIEnginesSettings: {
                            onOpenSettingsTab(.aiEngines)
                        },
                        onOpenPrivacySecuritySettings: {
                            onOpenSettingsTab(.security)
                        }
                    )
                )
            }
            if preferencesStore == nil {
                return AnyView(
                    OraAIEmbeddedSettingsView(
                        keychainStore: keychainStore,
                        userDefaults: nil,
                        onOpenAIEnginesSettings: {
                            onOpenSettingsTab(.aiEngines)
                        }
                    )
                )
            }
            return AnyView(
                OraAISettingsView(
                    configStore: .shared,
                    onOpenAIEnginesSettings: {
                        onOpenSettingsTab(.aiEngines)
                    },
                    onOpenPrivacySecuritySettings: {
                        onOpenSettingsTab(.security)
                    }
                )
            )
        }

        let extensions: () -> AnyView = {
            AnyView(
                PrismExtensionsSettingsSectionView(
                    manager: extensionManager,
                    onOpenURL: onOpenURL
                )
            )
        }

        let profiles: () -> AnyView = {
            AnyView(
                PrismProfilesSettingsSectionView(
                    manager: profileManager,
                    onSwitchProfile: onSwitchProfile,
                    onOpenGuestWindow: onOpenGuestWindow
                )
            )
        }

        return Slots(oraAI: oraAI, extensions: extensions, profiles: profiles)
    }
}

/// Live reactive wrapper keeping embedded `OraAISettingsView` synchronized with `SettingsViewModel`
/// policy transitions (Dual Zero-AI Security Test Mode banner, Touch ID toggle & auto-restore).
@MainActor
private struct LiveBoundOraAISettingsView: View {
    @ObservedObject var viewModel: SettingsViewModel
    let onOpenAIEnginesSettings: @MainActor () -> Void
    let onOpenPrivacySecuritySettings: @MainActor () -> Void

    var body: some View {
        OraAISettingsView(
            configStore: viewModel.oraAIConfigStore,
            mcpManager: .shared,
            isGlobalZeroAIEnabled: viewModel.activePolicy.zeroAiDomainsEnabled,
            isSecurityTestBypassActive: viewModel.isDualZeroAiSecurityTestBypassActive,
            onOpenAIEnginesSettings: onOpenAIEnginesSettings,
            onOpenPrivacySecuritySettings: onOpenPrivacySecuritySettings,
            onToggleZeroAIProtection: { enabled in
                await viewModel.setOraAIZeroAIProtectionEnabled(enabled)
            },
            onRestoreAllSecurityDefenses: {
                viewModel.restoreSafeDefaults()
            }
        )
    }
}

/// Real Chrome Extensions management card embedded inside `Settings -> 擴充功能`.
@MainActor
private struct PrismExtensionsSettingsSectionView: View {
    @ObservedObject var manager: ChromeExtensionManager
    let onOpenURL: @MainActor (String) -> Void

    @State private var installInput: String = ""
    @State private var isInstalling: Bool = false
    @State private var errorMessage: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Text("已安裝的擴充功能（\(manager.extensions.count)）")
                    .font(.system(size: 13.5, weight: .semibold))
                Spacer()
                Button("載入未封裝項目…") {
                    chooseUnpackedFolder()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Button("Chrome 線上應用程式商店") {
                    onOpenURL(ChromeExtensionManager.chromeWebStoreURLString)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }

            HStack(spacing: 8) {
                TextField("貼上 Chrome Web Store 網址或 32 碼擴充功能 ID", text: $installInput)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 12.5))
                Button(isInstalling ? "安裝中…" : "安裝") {
                    installFromInput()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(isInstalling || installInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }

            if let errorMessage, !errorMessage.isEmpty {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                        .font(.system(size: 12))
                    Text(errorMessage)
                        .font(.system(size: 12))
                        .foregroundStyle(.primary)
                        .lineLimit(3)
                    Spacer()
                    Button {
                        self.errorMessage = nil
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 10, weight: .semibold))
                    }
                    .buttonStyle(.plain)
                }
                .padding(10)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Color.orange.opacity(0.14))
                )
            }

            if manager.extensions.isEmpty {
                Text("尚未安裝擴充功能。可前往 Chrome 線上應用程式商店或載入本機未封裝擴充資料夾。")
                    .font(.system(size: 12.5))
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 8)
            } else {
                VStack(spacing: 8) {
                    ForEach(manager.extensions) { record in
                        extensionRow(record)
                    }
                }
            }
        }
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color(nsColor: .controlBackgroundColor).opacity(0.65))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(Color(nsColor: .separatorColor).opacity(0.6), lineWidth: 1)
        )
    }

    @ViewBuilder
    private func extensionRow(_ record: ChromeExtensionRecord) -> some View {
        HStack(spacing: 10) {
            extensionIcon(record)
                .frame(width: 28, height: 28)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(record.name)
                        .font(.system(size: 13, weight: .semibold))
                        .lineLimit(1)
                    Text("v\(record.version)")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                if !record.description.isEmpty {
                    Text(record.description)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 8)

            if let optionsURL = record.chromeExtensionURLString(relativePath: record.optionsPage) {
                Button("選項") {
                    onOpenURL(optionsURL)
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
            }

            Button {
                do {
                    _ = try manager.reloadExtension(id: record.id)
                    errorMessage = nil
                } catch {
                    errorMessage = error.localizedDescription
                }
            } label: {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 11))
            }
            .buttonStyle(.plain)
            .help("重新載入")

            Toggle(
                "",
                isOn: Binding(
                    get: { record.isEnabled },
                    set: { manager.setEnabled($0, forID: record.id) }
                )
            )
            .labelsHidden()
            .toggleStyle(.switch)
            .controlSize(.mini)

            Button {
                manager.removeExtension(id: record.id)
            } label: {
                Image(systemName: "trash")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .help("移除擴充功能")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color(nsColor: .windowBackgroundColor).opacity(0.45))
        )
    }

    @ViewBuilder
    private func extensionIcon(_ record: ChromeExtensionRecord) -> some View {
        if let iconURL = record.resolvedLocalFileURL(relativePath: record.iconPath),
           let nsImage = NSImage(contentsOf: iconURL)
        {
            Image(nsImage: nsImage)
                .resizable()
                .aspectRatio(contentMode: .fit)
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        } else {
            Image(systemName: "puzzlepiece.extension")
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(.secondary)
                .frame(width: 28, height: 28)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(Color.secondary.opacity(0.14))
                )
        }
    }

    private func chooseUnpackedFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "載入擴充功能"
        guard panel.runModal() == .OK, let folderURL = panel.url else { return }
        do {
            _ = try manager.loadUnpacked(from: folderURL)
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func installFromInput() {
        let trimmed = installInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        isInstalling = true
        errorMessage = nil
        Task { @MainActor in
            defer { isInstalling = false }
            do {
                _ = try await manager.installFromWebStore(input: trimmed)
                installInput = ""
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }
}

/// Real multi-profile management card embedded inside `Settings -> 開始使用`.
@MainActor
private struct PrismProfilesSettingsSectionView: View {
    @ObservedObject var manager: BrowserProfileManager
    let onSwitchProfile: @MainActor (BrowserProfile) -> Void
    let onOpenGuestWindow: @MainActor () -> Void

    @State private var isCreatingProfile: Bool = false
    @State private var newProfileName: String = ""
    @State private var newProfileColorHex: UInt32 = BrowserPreferencesStore.defaultProfileAccentColorHex
    @State private var signingInProfileID: String?
    @State private var signInEmail: String = ""
    @State private var signInLabel: String = ""
    @State private var errorMessage: String?

    private static let colorSwatches: [UInt32] = [
        0x737ADE, 0xFB542B, 0x22C55E, 0x3B82F6, 0xF59E0B, 0xEC4899,
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Text("設定檔管理（\(manager.profiles.count)）")
                    .font(.system(size: 13.5, weight: .semibold))
                Spacer()
                Button("開啟訪客視窗") {
                    _ = manager.createGuestProfile(broadcast: false)
                    onOpenGuestWindow()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Button(isCreatingProfile ? "取消" : "新增設定檔") {
                    isCreatingProfile.toggle()
                    if !isCreatingProfile {
                        newProfileName = ""
                    }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }

            if let errorMessage, !errorMessage.isEmpty {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                        .font(.system(size: 12))
                    Text(errorMessage)
                        .font(.system(size: 12))
                    Spacer()
                    Button {
                        self.errorMessage = nil
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 10, weight: .semibold))
                    }
                    .buttonStyle(.plain)
                }
                .padding(8)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Color.orange.opacity(0.14))
                )
            }

            if isCreatingProfile {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        TextField("設定檔名稱（例如：工作）", text: $newProfileName)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 12.5))
                        Button("建立") {
                            createNewProfile()
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .disabled(newProfileName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }

                    HStack(spacing: 8) {
                        ForEach(Self.colorSwatches, id: \.self) { hex in
                            Button {
                                newProfileColorHex = hex
                            } label: {
                                Circle()
                                    .fill(Self.color(from: hex))
                                    .frame(width: 20, height: 20)
                                    .overlay(
                                        Circle()
                                            .stroke(Color.primary, lineWidth: newProfileColorHex == hex ? 2 : 0)
                                            .padding(-2)
                                    )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .padding(10)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Color(nsColor: .windowBackgroundColor).opacity(0.5))
                )
            }

            VStack(spacing: 8) {
                ForEach(manager.profiles) { profile in
                    profileRow(profile)
                }
            }
        }
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color(nsColor: .controlBackgroundColor).opacity(0.65))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(Color(nsColor: .separatorColor).opacity(0.6), lineWidth: 1)
        )
    }

    @ViewBuilder
    private func profileRow(_ profile: BrowserProfile) -> some View {
        let isActive = (profile.id == manager.activeProfile.id)
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                ProfileAvatarCircle(profile: profile, size: 28)

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(profile.name)
                            .font(.system(size: 13, weight: .semibold))
                        if isActive {
                            Text("使用中")
                                .font(.system(size: 10.5, weight: .semibold))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(
                                    Capsule().fill(Color.accentColor.opacity(0.18))
                                )
                                .foregroundStyle(Color.accentColor)
                        }
                    }
                    Text(profile.statusSubtitle)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                }

                Spacer(minLength: 8)

                if !isActive {
                    Button("切換") {
                        do {
                            let switched = try manager.switchProfile(to: profile.id)
                            onSwitchProfile(switched)
                            errorMessage = nil
                        } catch {
                            errorMessage = error.localizedDescription
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                }

                if profile.isSignedIn {
                    Button("登出") {
                        do {
                            _ = try manager.signOut(profileID: profile.id)
                            errorMessage = nil
                        } catch {
                            errorMessage = error.localizedDescription
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                } else {
                    Button("登入") {
                        if signingInProfileID == profile.id {
                            signingInProfileID = nil
                        } else {
                            signingInProfileID = profile.id
                            signInLabel = profile.name
                            signInEmail = profile.email ?? ""
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                }

                if manager.profiles.count > 1 {
                    Button {
                        do {
                            _ = try manager.deleteProfile(id: profile.id, removeStorageFiles: false)
                            onSwitchProfile(manager.activeProfile)
                            errorMessage = nil
                        } catch {
                            errorMessage = error.localizedDescription
                        }
                    } label: {
                        Image(systemName: "trash")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("刪除設定檔")
                }
            }

            if signingInProfileID == profile.id {
                HStack(spacing: 8) {
                    TextField("顯示名稱", text: $signInLabel)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 12))
                    TextField("電子郵件（選填）", text: $signInEmail)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 12))
                    Button("確認登入") {
                        do {
                            _ = try manager.signIn(
                                profileID: profile.id,
                                accountLabel: signInLabel.trimmingCharacters(in: .whitespacesAndNewlines),
                                email: signInEmail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : signInEmail,
                                sessionToken: nil
                            )
                            signingInProfileID = nil
                            errorMessage = nil
                        } catch {
                            errorMessage = error.localizedDescription
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.mini)
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color(nsColor: .windowBackgroundColor).opacity(0.45))
        )
    }

    private func createNewProfile() {
        let trimmed = newProfileName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        do {
            let created = try manager.createProfile(
                name: trimmed,
                avatarColorHex: newProfileColorHex,
                switchImmediately: true
            )
            onSwitchProfile(created)
            newProfileName = ""
            isCreatingProfile = false
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private static func color(from hex: UInt32) -> Color {
        Color(
            .sRGB,
            red: Double((hex >> 16) & 0xFF) / 255.0,
            green: Double((hex >> 8) & 0xFF) / 255.0,
            blue: Double(hex & 0xFF) / 255.0,
            opacity: 1.0
        )
    }
}

/// Observable holder feeding active-tab related/conflicting local browsing memories into
/// `OraAISidebarHostingView` without reconstructing the SwiftUI sidebar hierarchy on tab switch.
@MainActor
private final class OraAIMemoryBannerModel: ObservableObject {
    @Published var hints: [LocalMemoryRelationHint] = []
    @Published var isDismissedForCurrentPage: Bool = false
}

/// Top slot embedded inside `OraAISidebarView` rendering `RelatedMemoryBannerCard` only when
/// relevant local memories exist for the active non-incognito, non-Zero-AI tab.
@MainActor
private struct OraAIMemoryBannerSlotView: View {
    @ObservedObject var model: OraAIMemoryBannerModel
    let onOpenURL: @MainActor (String) -> Void

    var body: some View {
        if !model.hints.isEmpty && !model.isDismissedForCurrentPage {
            RelatedMemoryBannerCard(
                hints: model.hints,
                onOpenURL: onOpenURL,
                onDismiss: {
                    model.hints = []
                }
            )
            .padding(.horizontal, 10)
            .padding(.top, 8)
        }
    }
}

// MARK: - Suppressed Unmanaged Chrome Window URL Router (EXT-02)

private let prismSuppressedChromeWindowURLTrampoline: PrismSuppressedChromeWindowURLCallback = {
    targetURLPtr, _ in
    let rawURL = String(cString: targetURLPtr)
    Task { @MainActor in
        _ = SuppressedChromeWindowRouter.shared.routeSuppressedURL(rawURL)
    }
}

/// Routes `http://`/`https://` URLs salvaged from suppressed unmanaged CEF Chrome windows into
/// the active native `BrowserWindowController` as a regular tab (ignoring `about:blank`/`chrome://`).
@MainActor
internal final class SuppressedChromeWindowRouter {
    static let shared = SuppressedChromeWindowRouter()

    private struct WeakControllerBox {
        weak var controller: BrowserWindowController?
    }

    private var entries: [WeakControllerBox] = []
    private var isCallbackRegistered = false
    private var lastRoutedURLTimestampByKey: [String: Date] = [:]
    private let duplicateSuppressionWindowSeconds: TimeInterval = 3.0

    private init() {}

    func register(_ controller: BrowserWindowController) {
        pruneDeallocated()
        if !entries.contains(where: { $0.controller === controller }) {
            entries.append(WeakControllerBox(controller: controller))
        }
        if !isCallbackRegistered {
            prism_cef_set_suppressed_chrome_window_url_callback(
                prismSuppressedChromeWindowURLTrampoline,
                nil
            )
            isCallbackRegistered = true
        }
    }

    func unregister(_ controller: BrowserWindowController) {
        entries.removeAll { $0.controller == nil || $0.controller === controller }
        if entries.isEmpty && isCallbackRegistered {
            prism_cef_set_suppressed_chrome_window_url_callback(nil, nil)
            isCallbackRegistered = false
        }
    }

    private static func dedupeKey(for urlString: String) -> String {
        if let storePage = ChromeExtensionManager.detectChromeWebStorePage(url: urlString) {
            return "cws:\(storePage.extensionID)"
        }
        return urlString.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    @discardableResult
    func routeSuppressedURL(_ rawURL: String, now: Date = Date()) -> Bool {
        pruneDeallocated()
        guard let safeURL = MigrationURLSanitizer.sanitize(rawURL) else {
            return false
        }
        let liveControllers = entries.compactMap(\.controller)
        let target = liveControllers.first(where: { $0.window?.isKeyWindow == true })
            ?? liveControllers.last(where: { !$0.isIncognito })
            ?? liveControllers.last
        guard let target else { return false }

        let key = Self.dedupeKey(for: safeURL)
        if let existingTab = target.tabManager.tabs.first(where: { Self.dedupeKey(for: $0.url) == key }) {
            _ = target.tabManager.selectTab(id: existingTab.id)
            lastRoutedURLTimestampByKey[key] = now
            if target.window?.isVisible == true {
                target.window?.makeKeyAndOrderFront(nil)
            }
            return true
        }

        if let lastTime = lastRoutedURLTimestampByKey[key],
           now.timeIntervalSince(lastTime) < duplicateSuppressionWindowSeconds
        {
            return false
        }
        lastRoutedURLTimestampByKey[key] = now

        target.tabManager.createTab(url: safeURL, select: true)
        if target.window?.isVisible == true {
            target.window?.makeKeyAndOrderFront(nil)
        }
        return true
    }

    /// Resets debounce history (used by deterministic unit tests).
    func resetDeduplicationStateForTesting() {
        lastRoutedURLTimestampByKey.removeAll()
    }

    private func pruneDeallocated() {
        entries.removeAll { $0.controller == nil }
    }
}
