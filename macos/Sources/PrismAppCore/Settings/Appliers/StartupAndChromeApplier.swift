import AppKit
import Foundation

// MARK: - RAII Notification Observer Box

/// Thread-safe RAII observer container guaranteeing all `NotificationCenter` tokens
/// are automatically removed upon `invalidate()` or `deinit` with zero leaks.
private final class StartupChromeObserverBox: @unchecked Sendable {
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

// MARK: - Chrome Live-Apply Hooks

/// Top-level alias so callers can reference either `ChromeHooks` or `StartupAndChromeApplier.ChromeHooks`.
public typealias ChromeHooks = StartupAndChromeApplier.ChromeHooks

// MARK: - Startup & Chrome Settings Applier

/// Reactive settings applier synchronizing startup behavior, theme mode, Home button destination,
/// Bookmarks Bar display mode, Side Panel display behavior/position, and toolbar chrome button toggles
/// across `UserDefaults` and `NotificationCenter` broadcasts.
@MainActor
public final class StartupAndChromeApplier {
    /// Decoupled `@MainActor` hook bundle allowing `BrowserWindowController` (or any host shell)
    /// to wire all startup and chrome preference broadcasts in a single assignment.
    @MainActor
    public struct ChromeHooks {
        public var onApplyStartupBehavior: (@MainActor (StartupPageBehavior, [String]) -> Void)?
        public var onApplyThemeMode: (@MainActor (BrowserThemeMode) -> Void)?
        public var onApplyHomeButtonDestination: (@MainActor (HomeButtonDestination, String) -> Void)?
        public var onApplyBookmarksBarDisplayMode: (@MainActor (BookmarksBarDisplayMode) -> Void)?
        public var onApplySidePanelPreferences: (@MainActor (SidePanelDisplayBehavior, SidePanelPosition) -> Void)?
        public var onApplyShowTabSearchButton: (@MainActor (Bool) -> Void)?
        public var onApplyShowHomeButton: (@MainActor (Bool) -> Void)?
        public var onApplyShowAllBookmarksButton: (@MainActor (Bool) -> Void)?
        public var onApplyToolbarButtonsVisibility: (@MainActor (_ showAiToolboxButton: Bool, _ showWorkflowRecorderButton: Bool) -> Void)?

        public init(
            onApplyStartupBehavior: (@MainActor (StartupPageBehavior, [String]) -> Void)? = nil,
            onApplyThemeMode: (@MainActor (BrowserThemeMode) -> Void)? = nil,
            onApplyHomeButtonDestination: (@MainActor (HomeButtonDestination, String) -> Void)? = nil,
            onApplyBookmarksBarDisplayMode: (@MainActor (BookmarksBarDisplayMode) -> Void)? = nil,
            onApplySidePanelPreferences: (@MainActor (SidePanelDisplayBehavior, SidePanelPosition) -> Void)? = nil,
            onApplyShowTabSearchButton: (@MainActor (Bool) -> Void)? = nil,
            onApplyShowHomeButton: (@MainActor (Bool) -> Void)? = nil,
            onApplyShowAllBookmarksButton: (@MainActor (Bool) -> Void)? = nil,
            onApplyToolbarButtonsVisibility: (@MainActor (_ showAiToolboxButton: Bool, _ showWorkflowRecorderButton: Bool) -> Void)? = nil
        ) {
            self.onApplyStartupBehavior = onApplyStartupBehavior
            self.onApplyThemeMode = onApplyThemeMode
            self.onApplyHomeButtonDestination = onApplyHomeButtonDestination
            self.onApplyBookmarksBarDisplayMode = onApplyBookmarksBarDisplayMode
            self.onApplySidePanelPreferences = onApplySidePanelPreferences
            self.onApplyShowTabSearchButton = onApplyShowTabSearchButton
            self.onApplyShowHomeButton = onApplyShowHomeButton
            self.onApplyShowAllBookmarksButton = onApplyShowAllBookmarksButton
            self.onApplyToolbarButtonsVisibility = onApplyToolbarButtonsVisibility
        }
    }
    private enum LegacyDefaultsKeys {
        static let bookmarksBarVisible = "com.projectprism.browser.bookmarksBarVisible"
        static let bookmarksBarDisplayMode = "com.projectprism.browser.bookmarksBarDisplayMode"
        static let showTabSearchButton = "com.projectprism.browser.showTabSearchButton"
        static let showHomeButton = "com.projectprism.browser.showHomeButton"
        static let sidePanelEnabled = "com.projectprism.browser.sidePanelEnabled"
    }

    private let preferencesStore: UserDefaults?
    private let browserPrefs: BrowserPreferencesStore
    private let notificationCenter: NotificationCenter
    private let observerBox: StartupChromeObserverBox

    /// Live UI hooks invoked whenever a subscribed setting changes (or when `applyCurrentState()` is called).
    public var hooks: ChromeHooks

    // MARK: - Synchronized Preference State

    public private(set) var startupBehavior: StartupPageBehavior
    public private(set) var startupSpecificURLs: [String]
    public private(set) var themeMode: BrowserThemeMode
    public private(set) var homeButtonDestination: HomeButtonDestination
    public private(set) var homeButtonCustomURL: String
    public private(set) var bookmarksBarDisplayMode: BookmarksBarDisplayMode
    public private(set) var sidePanelDisplayBehavior: SidePanelDisplayBehavior
    public private(set) var sidePanelPosition: SidePanelPosition
    public private(set) var showTabSearchButton: Bool
    public private(set) var showHomeButton: Bool
    public private(set) var showAllBookmarksButton: Bool
    public private(set) var showAiToolboxButton: Bool
    public private(set) var showWorkflowRecorderButton: Bool

    public init(
        preferencesStore: UserDefaults? = .standard,
        notificationCenter: NotificationCenter = .default,
        hooks: ChromeHooks = ChromeHooks()
    ) {
        self.preferencesStore = preferencesStore
        let prefs = BrowserPreferencesStore(userDefaults: preferencesStore)
        self.browserPrefs = prefs
        self.notificationCenter = notificationCenter
        self.observerBox = StartupChromeObserverBox(center: notificationCenter)
        self.hooks = hooks

        self.startupBehavior = prefs.loadStartupBehavior()
        self.startupSpecificURLs = prefs.loadStringArray(
            forKey: BrowserPreferencesStore.Keys.startupSpecificURLs,
            default: []
        )
        self.themeMode = prefs.loadThemeMode()
        self.homeButtonDestination = prefs.loadHomeButtonDestination()
        self.homeButtonCustomURL = prefs.loadString(
            forKey: BrowserPreferencesStore.Keys.homeButtonCustomURL,
            default: ""
        )
        self.bookmarksBarDisplayMode = Self.loadBookmarksBarDisplayMode(from: preferencesStore)

        let sidePanelFallbackEnabled: Bool
        if let store = preferencesStore,
           store.object(forKey: LegacyDefaultsKeys.sidePanelEnabled) != nil
        {
            sidePanelFallbackEnabled = store.bool(forKey: LegacyDefaultsKeys.sidePanelEnabled)
        } else {
            sidePanelFallbackEnabled = true
        }
        self.sidePanelDisplayBehavior = prefs.loadSidePanelDisplayBehavior(
            fallbackEnabled: sidePanelFallbackEnabled
        )
        self.sidePanelPosition = prefs.loadSidePanelPosition()

        if let store = preferencesStore,
           store.object(forKey: LegacyDefaultsKeys.showTabSearchButton) != nil
        {
            self.showTabSearchButton = store.bool(forKey: LegacyDefaultsKeys.showTabSearchButton)
        } else {
            self.showTabSearchButton = true
        }

        if let store = preferencesStore,
           store.object(forKey: LegacyDefaultsKeys.showHomeButton) != nil
        {
            self.showHomeButton = store.bool(forKey: LegacyDefaultsKeys.showHomeButton)
        } else {
            self.showHomeButton = false
        }

        self.showAllBookmarksButton = prefs.loadShowAllBookmarksButton()
        self.showAiToolboxButton = prefs.loadShowAiToolboxButton()
        self.showWorkflowRecorderButton = prefs.loadShowWorkflowRecorderButton()

        installObservers()
    }

    /// Re-reads all startup and chrome preferences from `preferencesStore` and optionally triggers hooks.
    public func reloadFromPreferences(applyHooks: Bool = false) {
        startupBehavior = browserPrefs.loadStartupBehavior()
        startupSpecificURLs = browserPrefs.loadStringArray(
            forKey: BrowserPreferencesStore.Keys.startupSpecificURLs,
            default: []
        )
        themeMode = browserPrefs.loadThemeMode()
        homeButtonDestination = browserPrefs.loadHomeButtonDestination()
        homeButtonCustomURL = browserPrefs.loadString(
            forKey: BrowserPreferencesStore.Keys.homeButtonCustomURL,
            default: ""
        )
        bookmarksBarDisplayMode = Self.loadBookmarksBarDisplayMode(from: preferencesStore)

        let sidePanelFallbackEnabled: Bool
        if let store = preferencesStore,
           store.object(forKey: LegacyDefaultsKeys.sidePanelEnabled) != nil
        {
            sidePanelFallbackEnabled = store.bool(forKey: LegacyDefaultsKeys.sidePanelEnabled)
        } else {
            sidePanelFallbackEnabled = true
        }
        sidePanelDisplayBehavior = browserPrefs.loadSidePanelDisplayBehavior(
            fallbackEnabled: sidePanelFallbackEnabled
        )
        sidePanelPosition = browserPrefs.loadSidePanelPosition()

        if let store = preferencesStore,
           store.object(forKey: LegacyDefaultsKeys.showTabSearchButton) != nil
        {
            showTabSearchButton = store.bool(forKey: LegacyDefaultsKeys.showTabSearchButton)
        } else {
            showTabSearchButton = true
        }

        if let store = preferencesStore,
           store.object(forKey: LegacyDefaultsKeys.showHomeButton) != nil
        {
            showHomeButton = store.bool(forKey: LegacyDefaultsKeys.showHomeButton)
        } else {
            showHomeButton = false
        }

        showAllBookmarksButton = browserPrefs.loadShowAllBookmarksButton()
        showAiToolboxButton = browserPrefs.loadShowAiToolboxButton()
        showWorkflowRecorderButton = browserPrefs.loadShowWorkflowRecorderButton()

        if applyHooks {
            applyCurrentState()
        }
    }

    /// Dispatches all currently loaded preference values to the attached `hooks`.
    public func applyCurrentState() {
        hooks.onApplyStartupBehavior?(startupBehavior, startupSpecificURLs)
        hooks.onApplyThemeMode?(themeMode)
        hooks.onApplyHomeButtonDestination?(homeButtonDestination, resolveHomeDestinationURL())
        hooks.onApplyBookmarksBarDisplayMode?(bookmarksBarDisplayMode)
        hooks.onApplySidePanelPreferences?(sidePanelDisplayBehavior, sidePanelPosition)
        hooks.onApplyShowTabSearchButton?(showTabSearchButton)
        hooks.onApplyShowHomeButton?(showHomeButton)
        hooks.onApplyShowAllBookmarksButton?(showAllBookmarksButton)
        hooks.onApplyToolbarButtonsVisibility?(showAiToolboxButton, showWorkflowRecorderButton)
    }

    /// Explicitly removes all `NotificationCenter` observers (also performed automatically on `deinit`).
    public func invalidate() {
        observerBox.removeAll()
    }

    // MARK: - Cold Start Resolution

    /// Resolves the ordered list of initial tab URLs to open on cold start based on `startupBehavior`:
    /// - `.newTab`: returns `["prism://newtab"]`.
    /// - `.continueWhereLeftOff` (`.continueLastSession`): sanitizes `savedSessionURLs`, falling back to `["prism://newtab"]` if empty.
    /// - `.specificPages`: sanitizes `startupSpecificURLs`, rejecting dangerous schemes (`javascript:`, `file:`, `data:`, `vbscript:`) and falling back to `["prism://newtab"]` if empty.
    public func resolveColdStartURLs(savedSessionURLs: [String]) -> [String] {
        switch startupBehavior {
        case .newTab:
            return [AddressBarInputResolver.newTabURL]
        case .continueLastSession:
            let sanitized = savedSessionURLs.compactMap { Self.sanitizeStartupURL($0) }
            return sanitized.isEmpty ? [AddressBarInputResolver.newTabURL] : sanitized
        case .specificPages:
            let sanitized = startupSpecificURLs.compactMap { Self.sanitizeStartupURL($0) }
            return sanitized.isEmpty ? [AddressBarInputResolver.newTabURL] : sanitized
        }
    }

    // MARK: - Home Button Destination Resolution

    /// Resolves the navigable URL opened when clicking the toolbar Home button:
    /// - `.newTab`: returns `"prism://newtab"`.
    /// - `.customURL`: validates `homeButtonCustomURL` strictly as a safe `http`/`https` URL; falls back to `"prism://newtab"` if empty or invalid.
    public func resolveHomeDestinationURL() -> String {
        switch homeButtonDestination {
        case .newTab:
            return AddressBarInputResolver.newTabURL
        case .customURL:
            return Self.sanitizeWebURL(homeButtonCustomURL) ?? AddressBarInputResolver.newTabURL
        }
    }

    // MARK: - Side Panel & Bookmarks Bar Effective Visibility

    /// Computes whether the Side Panel should currently be visible under `sidePanelDisplayBehavior`:
    /// - `.always`: always `true`.
    /// - `.onHover`: `true` when either the panel is open or the pointer is hovering the trigger edge.
    /// - `.never`: always `false`.
    public func effectiveSidePanelVisibility(isPanelOpen: Bool, isHoveringEdge: Bool) -> Bool {
        Self.effectiveSidePanelVisibility(
            behavior: sidePanelDisplayBehavior,
            isPanelOpen: isPanelOpen,
            isHoveringEdge: isHoveringEdge
        )
    }

    /// Pure static helper computing Side Panel visibility for any `SidePanelDisplayBehavior`.
    public static func effectiveSidePanelVisibility(
        behavior: SidePanelDisplayBehavior,
        isPanelOpen: Bool,
        isHoveringEdge: Bool
    ) -> Bool {
        switch behavior {
        case .always:
            return true
        case .onHover:
            return isPanelOpen || isHoveringEdge
        case .never:
            return false
        }
    }

    /// Computes whether the Bookmarks Bar should currently be visible under `bookmarksBarDisplayMode`:
    /// - `.always`: always `true`.
    /// - `.newTabOnly`: `true` only when the active tab is the native New Tab page.
    /// - `.never`: always `false`.
    public func effectiveBookmarksBarVisible(isActiveTabNewTab: Bool) -> Bool {
        Self.effectiveBookmarksBarVisible(
            mode: bookmarksBarDisplayMode,
            isActiveTabNewTab: isActiveTabNewTab
        )
    }

    /// Pure static helper computing Bookmarks Bar visibility for any `BookmarksBarDisplayMode`.
    public static func effectiveBookmarksBarVisible(
        mode: BookmarksBarDisplayMode,
        isActiveTabNewTab: Bool
    ) -> Bool {
        switch mode {
        case .always:
            return true
        case .newTabOnly:
            return isActiveTabNewTab
        case .never:
            return false
        }
    }

    // MARK: - Strict URL Sanitization

    /// Strictly validates and normalizes a raw URL into a safe `http://` or `https://` URL string.
    ///
    /// Rejects `javascript:`, `file:`, `data:`, `vbscript:`, `blob:`, `about:`, `prism://`,
    /// control characters, whitespace-containing free text, and non-URL search terms.
    public static func sanitizeWebURL(_ rawURL: String) -> String? {
        sanitizeCandidateURL(rawURL, allowInternalPrismPages: false)
    }

    /// Validates and normalizes a cold-start URL (from saved sessions or startup specific pages).
    ///
    /// Allows safe `http://`/`https://` URLs (including bare domains/loopback normalized via `AddressBarInputResolver`)
    /// and validated internal `prism://` routes, while strictly rejecting `javascript:`, `file:`, `data:`,
    /// `vbscript:`, `blob:`, `about:`, control characters, and arbitrary search text.
    public static func sanitizeStartupURL(_ rawURL: String) -> String? {
        sanitizeCandidateURL(rawURL, allowInternalPrismPages: true)
    }

    private static func sanitizeCandidateURL(
        _ rawURL: String,
        allowInternalPrismPages: Bool
    ) -> String? {
        let trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return nil
        }

        // Reject ASCII control characters (NUL, CR, LF, etc.) and internal whitespace.
        for scalar in trimmed.unicodeScalars {
            if scalar.value < 0x20 || scalar.value == 0x7F {
                return nil
            }
            if CharacterSet.whitespacesAndNewlines.contains(scalar) {
                return nil
            }
        }

        let lower = trimmed.lowercased()

        // Explicitly reject dangerous and unsupported executable/local schemes before any resolver normalization.
        if lower.hasPrefix("javascript:")
            || lower.hasPrefix("file:")
            || lower.hasPrefix("data:")
            || lower.hasPrefix("vbscript:")
            || lower.hasPrefix("blob:")
            || lower.hasPrefix("about:")
        {
            return nil
        }

        // Handle validated internal `prism://` pages only when explicitly allowed (cold start).
        if AddressBarInputResolver.isInternalPageURL(trimmed) {
            guard allowInternalPrismPages else {
                return nil
            }
            return AddressBarInputResolver.resolve(trimmed)
        }

        // Fast-path explicit `http://` or `https://` through `MigrationURLSanitizer`.
        if lower.hasPrefix("http://") || lower.hasPrefix("https://") {
            return MigrationURLSanitizer.sanitize(trimmed)
        }

        // Reject any other explicit scheme (e.g. `ftp://`, `mailto:`, `chrome://`, `chrome-extension://`).
        if trimmed.contains("://") {
            return nil
        }

        let authorityPart = String(trimmed.split(separator: "/", maxSplits: 1).first ?? Substring(trimmed))

        // Handle bare IPv6 loopback `[::1]` or `[::1]:port` directly.
        if authorityPart.hasPrefix("[::1]") {
            let suffix = authorityPart.dropFirst("[::1]".count)
            guard suffix.isEmpty || isValidPortSuffix(suffix) else {
                return nil
            }
            return MigrationURLSanitizer.sanitize("http://\(trimmed)")
        }

        // If a colon appears in a schemeless authority, allow ONLY `<host>:<numeric-port>`.
        if let colonIndex = authorityPart.firstIndex(of: ":") {
            let hostPart = String(authorityPart[..<colonIndex])
            let portSuffix = authorityPart[colonIndex...]
            guard isValidPortSuffix(portSuffix),
                  isBareLoopbackOrDomain(hostPart)
            else {
                return nil
            }
        } else {
            guard isBareLoopbackOrDomain(authorityPart) else {
                return nil
            }
        }

        // Normalize bare domain or loopback via `AddressBarInputResolver` and re-verify via `MigrationURLSanitizer`.
        let resolved = AddressBarInputResolver.resolve(trimmed)
        return MigrationURLSanitizer.sanitize(resolved)
    }

    private static func isValidPortSuffix(_ suffix: Substring) -> Bool {
        guard suffix.first == ":" else { return false }
        let digits = suffix.dropFirst()
        guard !digits.isEmpty, digits.allSatisfy(\.isASCII), digits.allSatisfy(\.isNumber),
              let port = Int(digits), (1...65_535).contains(port)
        else {
            return false
        }
        return true
    }

    private static func isBareLoopbackOrDomain(_ host: String) -> Bool {
        let lower = host.lowercased()
        if lower == "localhost" || lower == "127.0.0.1" {
            return true
        }
        guard lower.contains("."), !lower.hasPrefix("."), !lower.hasSuffix(".") else {
            return false
        }
        let labels = lower.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.count >= 2 else {
            return false
        }
        // Allow IPv4 literals (e.g. 192.168.1.1) or standard DNS domain names (TLD >= 2 chars).
        let isIPv4 = labels.count == 4 && labels.allSatisfy { label in
            !label.isEmpty && label.allSatisfy(\.isNumber) && (0...255).contains(Int(label) ?? -1)
        }
        if isIPv4 {
            return true
        }
        guard let tld = labels.last, tld.count >= 2 else {
            return false
        }
        return labels.allSatisfy { label in
            !label.isEmpty && label.allSatisfy { ch in
                ch.isASCII && (ch.isLetter || ch.isNumber || ch == "-")
            }
        }
    }

    private static func loadBookmarksBarDisplayMode(from store: UserDefaults?) -> BookmarksBarDisplayMode {
        if let rawMode = store?.string(forKey: LegacyDefaultsKeys.bookmarksBarDisplayMode),
           let parsed = BookmarksBarDisplayMode(rawValue: rawMode)
        {
            return parsed
        }
        if store?.bool(forKey: LegacyDefaultsKeys.bookmarksBarVisible) == true {
            return .always
        }
        return .newTabOnly
    }

    // MARK: - Notification Subscriptions

    private func installObservers() {
        // 1. Startup Behavior (previously NO-LISTENER)
        let startupToken = notificationCenter.addObserver(
            forName: BrowserPreferencesBroadcast.didChangeStartupBehaviorNotification,
            object: nil,
            queue: nil
        ) { [weak self] notification in
            let rawBehavior = notification.userInfo?[BrowserPreferencesBroadcast.startupBehaviorUserInfoKey] as? String
            let rawURLs = notification.userInfo?[BrowserPreferencesBroadcast.startupSpecificURLsUserInfoKey] as? [String]
            Self.dispatchOnMainActor {
                guard let self else { return }
                var changed = false
                if let rawBehavior, let behavior = StartupPageBehavior(rawValue: rawBehavior) {
                    self.startupBehavior = behavior
                    changed = true
                }
                if let rawURLs {
                    self.startupSpecificURLs = rawURLs
                    changed = true
                }
                if changed {
                    self.hooks.onApplyStartupBehavior?(self.startupBehavior, self.startupSpecificURLs)
                }
            }
        }
        observerBox.add(startupToken)

        // 2. Theme Mode
        let themeToken = notificationCenter.addObserver(
            forName: BrowserPreferencesBroadcast.didChangeThemeModeNotification,
            object: nil,
            queue: nil
        ) { [weak self] notification in
            let rawTheme = notification.userInfo?[BrowserPreferencesBroadcast.themeModeUserInfoKey] as? String
            Self.dispatchOnMainActor {
                guard let self, let rawTheme, let mode = BrowserThemeMode(rawValue: rawTheme) else {
                    return
                }
                self.themeMode = mode
                self.hooks.onApplyThemeMode?(mode)
            }
        }
        observerBox.add(themeToken)

        // 3. Home Button Destination & Custom URL
        let homeDestToken = notificationCenter.addObserver(
            forName: BrowserPreferencesBroadcast.didChangeHomeButtonDestinationNotification,
            object: nil,
            queue: nil
        ) { [weak self] notification in
            let rawDest = notification.userInfo?[BrowserPreferencesBroadcast.homeButtonDestinationUserInfoKey] as? String
            let customURL = notification.userInfo?[BrowserPreferencesBroadcast.homeButtonCustomURLUserInfoKey] as? String
            Self.dispatchOnMainActor {
                guard let self else { return }
                var changed = false
                if let rawDest, let dest = HomeButtonDestination(rawValue: rawDest) {
                    self.homeButtonDestination = dest
                    changed = true
                }
                if let customURL {
                    self.homeButtonCustomURL = customURL
                    changed = true
                }
                if changed {
                    self.hooks.onApplyHomeButtonDestination?(
                        self.homeButtonDestination,
                        self.resolveHomeDestinationURL()
                    )
                }
            }
        }
        observerBox.add(homeDestToken)

        // 4. Bookmarks Bar Display Mode
        let bookmarksModeToken = notificationCenter.addObserver(
            forName: BraveAppearanceBroadcast.didChangeBookmarksBarDisplayModeNotification,
            object: nil,
            queue: nil
        ) { [weak self] notification in
            let rawMode = notification.userInfo?[BraveAppearanceBroadcast.bookmarksBarDisplayModeUserInfoKey] as? String
            Self.dispatchOnMainActor {
                guard let self, let rawMode, let mode = BookmarksBarDisplayMode(rawValue: rawMode) else {
                    return
                }
                self.bookmarksBarDisplayMode = mode
                self.hooks.onApplyBookmarksBarDisplayMode?(mode)
            }
        }
        observerBox.add(bookmarksModeToken)

        // 5. Side Panel Display Behavior & Position
        let sidePanelPrefsToken = notificationCenter.addObserver(
            forName: BrowserPreferencesBroadcast.didChangeSidePanelPreferencesNotification,
            object: nil,
            queue: nil
        ) { [weak self] notification in
            let rawBehavior = notification.userInfo?[BrowserPreferencesBroadcast.sidePanelDisplayBehaviorUserInfoKey] as? String
            let rawPosition = notification.userInfo?[BrowserPreferencesBroadcast.sidePanelPositionUserInfoKey] as? String
            Self.dispatchOnMainActor {
                guard let self else { return }
                var changed = false
                if let rawBehavior, let behavior = SidePanelDisplayBehavior(rawValue: rawBehavior) {
                    self.sidePanelDisplayBehavior = behavior
                    changed = true
                }
                if let rawPosition, let position = SidePanelPosition(rawValue: rawPosition) {
                    self.sidePanelPosition = position
                    changed = true
                }
                if changed {
                    self.hooks.onApplySidePanelPreferences?(
                        self.sidePanelDisplayBehavior,
                        self.sidePanelPosition
                    )
                }
            }
        }
        observerBox.add(sidePanelPrefsToken)

        // 5b. Legacy Side Panel Feature Enabled Toggle (keeps `.never` / `.always` synchronized)
        let sidePanelFeatureToken = notificationCenter.addObserver(
            forName: SidePanelPreferencesBroadcast.didChangeFeatureEnabledNotification,
            object: nil,
            queue: nil
        ) { [weak self] notification in
            let enabled = notification.userInfo?[SidePanelPreferencesBroadcast.isEnabledUserInfoKey] as? Bool
            Self.dispatchOnMainActor {
                guard let self, let enabled else { return }
                let nextBehavior: SidePanelDisplayBehavior
                if !enabled {
                    nextBehavior = .never
                } else if self.sidePanelDisplayBehavior == .never {
                    nextBehavior = .always
                } else {
                    return
                }
                guard self.sidePanelDisplayBehavior != nextBehavior else { return }
                self.sidePanelDisplayBehavior = nextBehavior
                self.hooks.onApplySidePanelPreferences?(
                    self.sidePanelDisplayBehavior,
                    self.sidePanelPosition
                )
            }
        }
        observerBox.add(sidePanelFeatureToken)

        // 6. Tab Search Button Visibility
        let tabSearchToken = notificationCenter.addObserver(
            forName: BraveAppearanceBroadcast.didChangeShowTabSearchButtonNotification,
            object: nil,
            queue: nil
        ) { [weak self] notification in
            let enabled = notification.userInfo?[BraveAppearanceBroadcast.isEnabledUserInfoKey] as? Bool
            Self.dispatchOnMainActor {
                guard let self, let enabled else { return }
                self.showTabSearchButton = enabled
                self.hooks.onApplyShowTabSearchButton?(enabled)
            }
        }
        observerBox.add(tabSearchToken)

        // 7. Home Button Visibility
        let showHomeToken = notificationCenter.addObserver(
            forName: BraveAppearanceBroadcast.didChangeShowHomeButtonNotification,
            object: nil,
            queue: nil
        ) { [weak self] notification in
            let enabled = notification.userInfo?[BraveAppearanceBroadcast.isEnabledUserInfoKey] as? Bool
            Self.dispatchOnMainActor {
                guard let self, let enabled else { return }
                self.showHomeButton = enabled
                self.hooks.onApplyShowHomeButton?(enabled)
            }
        }
        observerBox.add(showHomeToken)

        // 8. All Bookmarks Button Visibility
        let showAllBookmarksToken = notificationCenter.addObserver(
            forName: BrowserPreferencesBroadcast.didChangeShowAllBookmarksButtonNotification,
            object: nil,
            queue: nil
        ) { [weak self] notification in
            let visible = notification.userInfo?[BrowserPreferencesBroadcast.showAllBookmarksButtonUserInfoKey] as? Bool
            Self.dispatchOnMainActor {
                guard let self, let visible else { return }
                self.showAllBookmarksButton = visible
                self.hooks.onApplyShowAllBookmarksButton?(visible)
            }
        }
        observerBox.add(showAllBookmarksToken)

        // 9. Toolbar Buttons Visibility (AI Toolbox & Workflow Recorder)
        let toolbarButtonsToken = notificationCenter.addObserver(
            forName: BrowserPreferencesBroadcast.didChangeToolbarButtonsVisibilityNotification,
            object: nil,
            queue: nil
        ) { [weak self] notification in
            let showAi = notification.userInfo?[BrowserPreferencesBroadcast.showAiToolboxButtonUserInfoKey] as? Bool
            let showRecorder = notification.userInfo?[BrowserPreferencesBroadcast.showWorkflowRecorderButtonUserInfoKey] as? Bool
            Self.dispatchOnMainActor {
                guard let self else { return }
                var changed = false
                if let showAi {
                    self.showAiToolboxButton = showAi
                    changed = true
                }
                if let showRecorder {
                    self.showWorkflowRecorderButton = showRecorder
                    changed = true
                }
                if changed {
                    self.hooks.onApplyToolbarButtonsVisibility?(
                        self.showAiToolboxButton,
                        self.showWorkflowRecorderButton
                    )
                }
            }
        }
        observerBox.add(toolbarButtonsToken)
    }

    private nonisolated static func dispatchOnMainActor(_ work: @escaping @MainActor @Sendable () -> Void) {
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                work()
            }
        } else {
            Task { @MainActor in
                work()
            }
        }
    }
}
