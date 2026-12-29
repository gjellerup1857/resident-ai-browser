import AppKit
import CefBridge
import Foundation
import os
import PrismCoreService
import PrismSecurity

/// Non-isolated observer box ensuring `NotificationCenter` tokens are safely removed on deinit.
private final class AppDelegateObserverBox: @unchecked Sendable {
    private let lock = NSLock()
    private let center: NotificationCenter
    private var tokens: [NSObjectProtocol] = []

    init(center: NotificationCenter = .default) {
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

public extension Notification.Name {
    /// Posted when Settings or an extension installation surface requests a clean,
    /// session-preserving relaunch so Chromium picks up newly registered `--load-extension` paths.
    static let prismRequestAppRelaunch = Notification.Name("com.projectprism.browser.requestAppRelaunch")
}

/// Pure native AppKit application delegate orchestrating Live CEF runtime lifecycle,
/// Rust `PrismCoreService`, unforgeable Red-Action `NSPanel` protection,
/// live localized menu bar synchronization, Chrome extensions bridge, multi-profile routing,
/// and multi-window management.
@MainActor
public final class PrismAppDelegate: NSObject, NSApplicationDelegate, BrowserMenuActions {
    public static let lastSessionURLsDefaultsKey = "com.projectprism.browser.lastSessionURLs"
    public static let pendingRelaunchRestoreSessionDefaultsKey = "com.projectprism.browser.pendingRelaunchRestoreSession"

    public let coreService: PrismCoreService
    public let redActionPresenter: RedActionConfirmationPresenter
    public let windowManager: WindowManager
    public let autoInitializeCefRuntime: Bool
    public let cefCacheDirectoryURL: URL

    public private(set) var coldStartDurationMs: Double = 0
    public private(set) var didInitializeCefRuntime: Bool = false
    public private(set) var didExitEarlyForExistingInstance: Bool = false

    private let earlyExitHandler: (@MainActor () -> Void)?
    private let cefInitializer: ((String) -> (initialized: Bool, relaunchNotified: Bool))?
    private let relaunchCallbackRegistered = OSAllocatedUnfairLock(initialState: false)
    private let observerBox = AppDelegateObserverBox(center: .default)
    private var suppressedWindowIDs: Set<ObjectIdentifier> = []
    private var remoteMcpMenuBarController: RemoteMcpMenuBarStatusController?
    private var isRestoringFixedDomainRemoteMcp: Bool = false

    private static var isRunningUnderUnitTests: Bool {
        let env = ProcessInfo.processInfo.environment
        let processName = ProcessInfo.processInfo.processName.lowercased()
        return env["XCTestConfigurationFilePath"] != nil
            || NSClassFromString("XCTestCase") != nil
            || processName.contains("xctest")
            || processName.contains("testing-helper")
            || processName.contains("swiftpm-testing")
            || !Bundle.main.bundlePath.hasSuffix(".app")
    }

    private nonisolated static let cefRelaunchCallback: PrismCefAppRelaunchCallback = { rawURL, rawContext in
        guard let rawContext, Thread.isMainThread else { return }
        let requestedURL = rawURL.map { String(cString: $0) }
        let delegate = Unmanaged<PrismAppDelegate>.fromOpaque(rawContext).takeUnretainedValue()
        MainActor.assumeIsolated {
            delegate.handleAlreadyRunningAppRelaunch(requestedURL: requestedURL)
        }
    }

    /// Resolves an optional startup URL or search query from CLI arguments (`--prism-url=<value>`)
    /// or environment variables (`PRISM_STARTUP_INPUT`, `PRISM_INITIAL_URL`) via `AddressBarInputResolver`,
    /// rejecting dangerous executable schemes and falling back to `AddressBarInputResolver.defaultHomeURL`.
    public static func resolveStartupURL(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        arguments: [String] = CommandLine.arguments
    ) -> String {
        var rawCandidate: String?
        let urlArgPrefix = "--prism-url="
        for arg in arguments where arg.hasPrefix(urlArgPrefix) {
            let trimmed = String(arg.dropFirst(urlArgPrefix.count))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                rawCandidate = trimmed
                break
            }
        }

        if rawCandidate == nil {
            for key in ["PRISM_STARTUP_INPUT", "PRISM_INITIAL_URL"] {
                if let value = environment[key]?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !value.isEmpty
                {
                    rawCandidate = value
                    break
                }
            }
        }

        guard let rawCandidate else {
            return AddressBarInputResolver.defaultHomeURL
        }
        return AddressBarInputResolver.resolve(
            rawCandidate,
            extendedSearchEngine: BrowserPreferencesStore(userDefaults: .standard).loadDefaultExtendedSearchEngine()
        )
    }

    /// Resolves the ordered list of startup tab URLs taking CLI/environment overrides first,
    /// then honoring "Settings -> Get Started -> On Startup" (`newTab`, `continueLastSession`, `specificPages`).
    public static func resolveStartupURLs(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        arguments: [String] = CommandLine.arguments,
        preferencesStore: UserDefaults? = .standard
    ) -> [String] {
        let urlArgPrefix = "--prism-url="
        let hasExplicitArg = arguments.contains { arg in
            arg.hasPrefix(urlArgPrefix)
                && !arg.dropFirst(urlArgPrefix.count).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        let hasExplicitEnv = ["PRISM_STARTUP_INPUT", "PRISM_INITIAL_URL"].contains { key in
            !(environment[key]?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        }
        if hasExplicitArg || hasExplicitEnv {
            return [resolveStartupURL(environment: environment, arguments: arguments)]
        }

        guard let preferencesStore else {
            return [AddressBarInputResolver.defaultHomeURL]
        }

        let prefs = BrowserPreferencesStore(userDefaults: preferencesStore)
        let extendedSearchEngine = prefs.loadDefaultExtendedSearchEngine()

        let savedSession = prefs
            .loadStringArray(forKey: lastSessionURLsDefaultsKey, default: [])
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .map { AddressBarInputResolver.resolve($0, extendedSearchEngine: extendedSearchEngine) }

        // One-shot lossless session restore triggered by `relaunchAppPreservingSession()`,
        // preserving open tabs even when the user's normal startup behavior is `.newTab`.
        if preferencesStore.bool(forKey: pendingRelaunchRestoreSessionDefaultsKey), !savedSession.isEmpty {
            return savedSession
        }

        let startupApplier = StartupAndChromeApplier(
            preferencesStore: preferencesStore,
            notificationCenter: NotificationCenter()
        )
        defer { startupApplier.invalidate() }
        return startupApplier.resolveColdStartURLs(savedSessionURLs: savedSession)
    }

    /// Resolves whether Settings should automatically open on launch (for automated UI verification)
    /// when `PRISM_OPEN_SETTINGS_ON_LAUNCH == "1"`, with an optional `PRISM_SETTINGS_TAB` raw value.
    public static func resolveStartupSettingsLaunch(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> (shouldOpen: Bool, tab: SettingsTab?) {
        guard environment["PRISM_OPEN_SETTINGS_ON_LAUNCH"] == "1" else {
            return (false, nil)
        }
        let rawTab = environment["PRISM_SETTINGS_TAB"]?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let requestedTab = rawTab.isEmpty ? nil : SettingsTab(rawValue: rawTab)
        return (true, requestedTab)
    }

    /// Resolves whether the Brave-style `☰` overflow menu popover should automatically present on launch
    /// (exclusively for automated UI verification when `PRISM_OPEN_MENU_ON_LAUNCH == "1"`).
    public static func shouldOpenMenuOnLaunch(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        environment["PRISM_OPEN_MENU_ON_LAUNCH"] == "1"
    }

    /// Canonical macOS Application Support cache directory for Chromium/CEF profile persistence,
    /// with an optional `PRISM_CEF_CACHE_DIR` absolute-path override for isolated instances.
    public static func defaultCefCacheDirectoryURL(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> URL {
        if let overridePath = environment["PRISM_CEF_CACHE_DIR"]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !overridePath.isEmpty,
           overridePath.hasPrefix("/")
        {
            return URL(fileURLWithPath: overridePath, isDirectory: true).standardizedFileURL
        }
        let appSupport = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first ?? FileManager.default.temporaryDirectory
        return appSupport
            .appendingPathComponent("com.projectprism.browser.macos", isDirectory: true)
            .appendingPathComponent("cef-cache", isDirectory: true)
    }

    public init(
        coreService: PrismCoreService = PrismCoreService(),
        keychainStore: PrismKeychainStore = .system(),
        authGate: LocalAuthGate = .live,
        redActionPresenter: RedActionConfirmationPresenter = RedActionConfirmationPresenter(),
        autoInitializeCefRuntime: Bool = true,
        cefCacheDirectoryURL: URL? = nil,
        earlyExitHandler: (@MainActor () -> Void)? = nil,
        cefInitializer: ((String) -> (initialized: Bool, relaunchNotified: Bool))? = nil
    ) {
        self.coreService = coreService
        self.redActionPresenter = redActionPresenter
        self.autoInitializeCefRuntime = autoInitializeCefRuntime
        self.cefCacheDirectoryURL = cefCacheDirectoryURL ?? Self.defaultCefCacheDirectoryURL()
        self.earlyExitHandler = earlyExitHandler
        self.cefInitializer = cefInitializer

        // Immediately register the unforgeable native AppKit Red-Action NSPanel handler so every
        // Red-tier browser action and cross-pane taint transfer is protected from app launch,
        // including secondary browser windows opened via Cmd+N (`WindowManager`).
        self.redActionPresenter.attach(to: coreService)
        BrowserWindowController.registerRedActionPresenter(redActionPresenter, for: coreService)
        self.windowManager = WindowManager(
            coreService: coreService,
            keychainStore: keychainStore,
            authGate: authGate
        )
        super.init()
    }

    deinit {
        unregisterRelaunchCallback()
    }

    public func applicationDidFinishLaunching(_ notification: Notification) {
        let startNanos = DispatchTime.now().uptimeNanoseconds

        didExitEarlyForExistingInstance = false
        redActionPresenter.attach(to: coreService)
        registerRelaunchCallback()

        let isRunningUnderTests = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
            || NSClassFromString("XCTestCase") != nil

        // Register enabled Chrome extensions, preferred locale/Accept-Language, & hardware
        // acceleration BEFORE `prism_cef_runtime_initialize` so CEF `--lang`, `settings.locale`,
        // `settings.accept_language_list`, `--load-extension`, and GPU flags take effect at startup.
        if !isRunningUnderTests {
            applyNativeDockIconIfAvailable()
            let startupPrefs = BrowserPreferencesStore(userDefaults: .standard)
            let hwAccelEnabled = startupPrefs.loadBool(
                forKey: BrowserPreferencesStore.Keys.hardwareAccelerationEnabled,
                default: true
            )
            prism_cef_runtime_set_hardware_acceleration_enabled(hwAccelEnabled)
            let startupAcceptLanguages = LanguageDownloadAutofillApplier.buildNormalizedAcceptLanguageCSV(
                interfaceLanguage: startupPrefs.loadInterfaceDisplayLanguage(),
                preferredLanguages: startupPrefs.loadPreferredLanguages()
            )
            startupAcceptLanguages.withCString { cLanguages in
                prism_cef_runtime_set_accept_languages(cLanguages)
            }
            ChromeExtensionManager.shared.syncWithCefBridge()
            ChromeExtensionManager.shared.startObservingCefStoreCallbacks()
        }

        if autoInitializeCefRuntime {
            let cachePath = cefCacheDirectoryURL.path
            let initResult: (initialized: Bool, relaunchNotified: Bool)
            if let cefInitializer {
                initResult = cefInitializer(cachePath)
            } else {
                try? FileManager.default.createDirectory(
                    at: cefCacheDirectoryURL,
                    withIntermediateDirectories: true,
                    attributes: [.posixPermissions: NSNumber(value: Int16(0o700))]
                )
                let initialized = cachePath.withCString { cPath in
                    prism_cef_runtime_initialize(cPath)
                }
                let relaunchNotified = initialized ? false : prism_cef_runtime_was_relaunch_notified()
                initResult = (initialized: initialized, relaunchNotified: relaunchNotified)
            }

            didInitializeCefRuntime = initResult.initialized
            if !initResult.initialized && initResult.relaunchNotified {
                didExitEarlyForExistingInstance = true
                unregisterRelaunchCallback()
                if let earlyExitHandler {
                    earlyExitHandler()
                } else {
                    NSApp?.terminate(nil)
                }
                return
            }

            DownloadManager.shared.installCefCallbacks()
            let prefs = BrowserPreferencesStore(userDefaults: .standard)
            if !isRunningUnderTests {
                prefs.loadThemeMode().applyToApplication()
            }
            let acceptLanguagesCSV = LanguageDownloadAutofillApplier.buildNormalizedAcceptLanguageCSV(
                interfaceLanguage: prefs.loadInterfaceDisplayLanguage(),
                preferredLanguages: prefs.loadPreferredLanguages()
            )
            acceptLanguagesCSV.withCString { cLanguages in
                prism_cef_runtime_set_accept_languages(cLanguages)
            }
        }

        // Initialize multi-language synchronization and live macOS top menu bar hot-reloading.
        if !isRunningUnderTests {
            BrowserLocalization.shared.syncFromPreferences()
        }
        observerBox.removeAll()
        observerBox.add(
            BrowserMenuBuilder.installLiveLocaleMenuUpdates(
                target: nil,
                notificationCenter: .default,
                application: NSApp
            )
        )
        subscribeToProfileNotifications()
        subscribeToAppRelaunchNotifications()
        installUnexpectedChromiumWindowGuard()
        _ = BrowserMenuBuilder.rebuildMainMenu(target: nil, application: NSApp)

        let startupURLs = Self.resolveStartupURLs(
            preferencesStore: isRunningUnderTests ? nil : .standard
        )
        if !isRunningUnderTests {
            UserDefaults.standard.removeObject(forKey: Self.pendingRelaunchRestoreSessionDefaultsKey)
        }
        let primaryStartupURL = startupURLs.first ?? AddressBarInputResolver.defaultHomeURL
        let controller = windowManager.openNewWindow(
            initialURL: primaryStartupURL,
            show: true
        )
        for extraURL in startupURLs.dropFirst() {
            controller.tabManager.createTab(url: extraURL, select: false)
        }
        controller.setRedActionPresenter(redActionPresenter)
        NSApp?.activate(ignoringOtherApps: true)

        let startupSettings = Self.resolveStartupSettingsLaunch()
        if startupSettings.shouldOpen {
            _ = controller.openSettingsInTab(selecting: startupSettings.tab)
        }

        if Self.shouldOpenMenuOnLaunch() {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak controller] in
                MainActor.assumeIsolated {
                    controller?.presentBraveOverflowMenuForCurrentWindow()
                }
            }
        }

        // Bind the live AuthenticatedSessionBridgeServer to the active non-incognito window.
        AuthenticatedSessionBridgeServer.shared.activeWindowProvider = { [weak self] in
            guard let self else { return nil }
            let nonIncognito = self.windowManager.windowControllers.filter { !$0.isIncognito }
            return nonIncognito.first(where: { $0.window?.isKeyWindow == true }) ?? nonIncognito.last
        }

        // Bind the native macOS menu bar Remote MCP Kill Switch indicator and OAuth token revocation hook.
        let revokeRemoteMcpSessions: @Sendable () async -> Void = {
            await MainActor.run {
                RemoteMcpFixedDomainPreferences.setDesiredActive(false, in: .standard)
            }
            await LocalMcpServerController.shared.revokeRemoteSessionsAndDisableRemoteMode()
        }
        RemoteMcpTunnelController.shared.defaultTokenRevoker = revokeRemoteMcpSessions
        remoteMcpMenuBarController?.teardown()
        remoteMcpMenuBarController = RemoteMcpMenuBarStatusController(
            tunnelController: .shared,
            installSystemStatusBarItem: !Self.isRunningUnderUnitTests,
            onRevokeSessionTokens: revokeRemoteMcpSessions
        )

        if !Self.isRunningUnderUnitTests {
            restorePersistentFixedDomainRemoteMcpIfNeeded()
        }

        let endNanos = DispatchTime.now().uptimeNanoseconds
        coldStartDurationMs = Double(endNanos - startNanos) / 1_000_000.0
    }

    /// Automatically restores the fixed-domain Remote MCP connection (either Project Prism's free
    /// official Cloudflare Workers Relay or a custom Cloudflare Named Tunnel) plus persisted OAuth
    /// state on app launch unless the user explicitly triggered the emergency Kill Switch.
    private func restorePersistentFixedDomainRemoteMcpIfNeeded() {
        guard !isRestoringFixedDomainRemoteMcp else {
            return
        }
        let prefs = RemoteMcpFixedDomainPreferences.load(from: .standard)
        guard prefs.autoStartOnLaunch, prefs.desiredActive else {
            return
        }
        let keychain = PrismKeychainStore.system()
        let fixedPort = prefs.fixedLocalPort
        let dataDir = PrismCoreService.defaultDataDirectoryURL().path
        let zeroAiPath = PrismCoreService.defaultZeroAiConfigPath()
        let customToolsPath = WebToMcpToolRegistry.shared.sharedFileURL?.path

        switch prefs.mode {
        case .officialFreeRelay:
            guard let (identity, secret) = try? PrismOfficialRelayIdentity.loadOrCreate(
                userDefaults: .standard,
                keychainStore: keychain
            ) else {
                return
            }
            isRestoringFixedDomainRemoteMcp = true
            Task { @MainActor [weak self] in
                defer { self?.isRestoringFixedDomainRemoteMcp = false }
                do {
                    let serverStatus = try await LocalMcpServerController.shared.startHttpServer(
                        port: fixedPort,
                        dataDir: dataDir,
                        zeroAiConfigPath: zeroAiPath,
                        seedDemoTargets: false,
                        enableExtensions: true,
                        customToolsFilePath: customToolsPath,
                        autoStartSessionBridge: true,
                        remotePublicHost: identity.relayHostname,
                        publicBasePath: identity.publicBasePath
                    )
                    _ = AuthenticatedSessionBridgeServer.shared.ensureDiscoveryFilePresentIfRunning()
                    _ = try await RemoteMcpTunnelController.shared.startOfficialRelay(
                        localBindAddress: serverStatus.boundAddress,
                        identity: identity,
                        secret: secret
                    )
                } catch {
                    RemoteMcpTunnelController.shared.stopProcessOnly()
                    _ = AuthenticatedSessionBridgeServer.shared.ensureDiscoveryFilePresentIfRunning()
                }
            }

        case .customCloudflareDomain:
            guard prefs.isHostnameValid,
                  let secret = try? keychain.getSecret(for: .cloudflareNamedTunnelToken)
            else {
                return
            }
            let token = secret.exposeUTF8String().trimmingCharacters(in: .whitespacesAndNewlines)
            guard !token.isEmpty else { return }
            let fixedHost = prefs.normalizedHostname

            isRestoringFixedDomainRemoteMcp = true
            Task { @MainActor [weak self] in
                defer { self?.isRestoringFixedDomainRemoteMcp = false }
                do {
                    let serverStatus = try await LocalMcpServerController.shared.startHttpServer(
                        port: fixedPort,
                        dataDir: dataDir,
                        zeroAiConfigPath: zeroAiPath,
                        seedDemoTargets: false,
                        enableExtensions: true,
                        customToolsFilePath: customToolsPath,
                        autoStartSessionBridge: true,
                        remotePublicHost: fixedHost
                    )
                    _ = AuthenticatedSessionBridgeServer.shared.ensureDiscoveryFilePresentIfRunning()
                    _ = try await RemoteMcpTunnelController.shared.startNamedCloudflareTunnel(
                        localBindAddress: serverStatus.boundAddress,
                        publicHostname: fixedHost,
                        tunnelToken: token
                    )
                } catch {
                    RemoteMcpTunnelController.shared.stopProcessOnly()
                    _ = AuthenticatedSessionBridgeServer.shared.ensureDiscoveryFilePresentIfRunning()
                }
            }
        }
    }

    /// Handles a CEF process-singleton relaunch notification forwarded from a secondary Prism
    /// instance sharing the same CEF cache path, reusing an existing native AppKit browser window
    /// instead of letting CEF spawn a default Chrome-styled window.
    public func handleAlreadyRunningAppRelaunch(requestedURL: String?) {
        let validatedURL = Self.validateRelaunchURL(requestedURL)

        if let existing = windowManager.windowControllers.first(where: { $0.window?.isKeyWindow == true })
            ?? windowManager.windowControllers.last
        {
            if let validatedURL {
                existing.tabManager.createTab(url: validatedURL, select: true)
            }
            existing.window?.makeKeyAndOrderFront(nil)
            NSApp?.activate(ignoringOtherApps: true)
        } else {
            let controller = windowManager.openNewWindow(
                initialURL: validatedURL ?? AddressBarInputResolver.defaultHomeURL,
                show: true
            )
            controller.setRedActionPresenter(redActionPresenter)
            controller.window?.makeKeyAndOrderFront(nil)
            NSApp?.activate(ignoringOtherApps: true)
        }
    }

    public func application(_ application: NSApplication, open urls: [URL]) {
        var openedAny = false
        for url in urls {
            guard let scheme = url.scheme?.lowercased(),
                  (scheme == "http" || scheme == "https"),
                  url.host != nil
            else {
                continue
            }

            let targetURL = url.absoluteString
            if let existing = windowManager.windowControllers.first(where: { $0.window?.isKeyWindow == true })
                ?? windowManager.windowControllers.last
            {
                existing.tabManager.createTab(url: targetURL, select: true)
                existing.window?.makeKeyAndOrderFront(nil)
            } else {
                let controller = windowManager.openNewWindow(
                    initialURL: targetURL,
                    show: true
                )
                controller.setRedActionPresenter(redActionPresenter)
            }
            openedAny = true
        }

        if openedAny {
            application.activate(ignoringOtherApps: true)
        }
    }

    public func applicationDidBecomeActive(_ notification: Notification) {
        _ = AuthenticatedSessionBridgeServer.shared.ensureDiscoveryFilePresentIfRunning()
        guard !Self.isRunningUnderUnitTests else {
            return
        }
        LocalMcpServerController.shared.refreshProcessState()
        let needsRemoteMcpRestore = !LocalMcpServerController.shared.isRunning
            || !RemoteMcpTunnelController.shared.isRunning
            || !AuthenticatedSessionBridgeServer.shared.isRunning
        if needsRemoteMcpRestore {
            restorePersistentFixedDomainRemoteMcpIfNeeded()
        }
    }

    public func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag {
            let controller = windowManager.openNewWindow(
                initialURL: AddressBarInputResolver.defaultHomeURL,
                show: true
            )
            controller.setRedActionPresenter(redActionPresenter)
        }
        return true
    }

    /// Pure, unit-testable policy determining whether closing the final browser window should
    /// terminate the app. Always returns `false` inside test runners or non-`.app` executables so
    /// closing test windows never calls `NSApp.terminate(nil)` and aborts the test host.
    public static func shouldTerminateAfterLastWindowClosed(
        preferencesStore: UserDefaults? = .standard,
        isRunningUnderTests: Bool? = nil,
        bundlePath: String = Bundle.main.bundlePath
    ) -> Bool {
        let runningInTestHost: Bool
        if let explicit = isRunningUnderTests {
            runningInTestHost = explicit
        } else {
            let env = ProcessInfo.processInfo.environment
            let processName = ProcessInfo.processInfo.processName.lowercased()
            runningInTestHost = env["XCTestConfigurationFilePath"] != nil
                || NSClassFromString("XCTestCase") != nil
                || processName.contains("xctest")
                || processName.contains("testing-helper")
                || !bundlePath.hasSuffix(".app")
        }
        guard !runningInTestHost else { return false }

        let prefs = BrowserPreferencesStore(userDefaults: preferencesStore)
        let continueInBackground = prefs.loadBool(
            forKey: BrowserPreferencesStore.Keys.continueRunningInBackground,
            default: false
        )
        return !continueInBackground
    }

    public func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        Self.shouldTerminateAfterLastWindowClosed()
    }

    public func applicationWillTerminate(_ notification: Notification) {
        let isRunningUnderTests = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
            || NSClassFromString("XCTestCase") != nil
        if !isRunningUnderTests {
            persistLastSessionURLs(to: .standard)
            performConfiguredExitPrivacyCleanup()
            ChromeExtensionManager.shared.stopObservingCefStoreCallbacks()
        }
        observerBox.removeAll()
        suppressedWindowIDs.removeAll()
        // Stop tunnel & server processes cleanly without wiping persisted fixed-domain OAuth state.
        RemoteMcpTunnelController.shared.stopProcessOnly()
        RemoteMcpTunnelController.shared.defaultTokenRevoker = nil
        remoteMcpMenuBarController?.teardown()
        remoteMcpMenuBarController = nil
        LocalMcpServerController.shared.stop()
        OraMcpClientManager.shared.disconnectAll()
        AuthenticatedSessionBridgeServer.shared.activeWindowProvider = nil
        AuthenticatedSessionBridgeServer.shared.stop()
        DownloadManager.shared.uninstallCefCallbacks()
        unregisterRelaunchCallback()
        windowManager.closeAllWindows()
        if autoInitializeCefRuntime && didInitializeCefRuntime {
            prism_cef_runtime_shutdown()
            didInitializeCefRuntime = false
        }
    }

    /// Applies the bundled `AppIcon.icns` (or `AppIcon-1024.png`) directly to
    /// `NSApp.applicationIconImage` at launch so macOS 26 (Tahoe) renders the
    /// running Dock icon at full native size without legacy `.icns` squircle-jail scaling.
    private func applyNativeDockIconIfAvailable() {
        let iconURL = Bundle.main.url(forResource: "AppIcon", withExtension: "icns")
            ?? Bundle.main.url(forResource: "AppIcon-1024", withExtension: "png")
        guard let iconURL, let iconImage = NSImage(contentsOf: iconURL) else {
            return
        }
        NSApp?.applicationIconImage = iconImage
    }

    @discardableResult
    private func persistLastSessionURLs(to store: UserDefaults?) -> Bool {
        guard let store else { return false }
        let urls = windowManager.windowControllers
            .filter { !$0.isIncognito }
            .flatMap { controller in
                controller.tabManager.tabs.map(\.url)
            }
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { url in
                !url.isEmpty
                    && url.caseInsensitiveCompare(AddressBarInputResolver.blankURL) != .orderedSame
            }
        guard !urls.isEmpty else { return false }
        store.set(urls, forKey: Self.lastSessionURLsDefaultsKey)
        return true
    }

    private func performConfiguredExitPrivacyCleanup() {
        let nonIncognitoControllers = windowManager.windowControllers.filter { !$0.isIncognito }
        let primaryStore = nonIncognitoControllers.first?.bookmarkHistoryStore
            ?? BookmarkHistoryStore(dataDirectoryPath: coreService.dataDirectoryPath)
        let applier = PrivacyAndClearDataApplier(
            preferencesStore: BrowserPreferencesStore(userDefaults: .standard),
            notificationCenter: NotificationCenter(),
            onClearHistorySince: { cutoff in
                (try? primaryStore.clearHistory(since: cutoff)) ?? 0
            },
            onClearCookiesAndCacheSince: { cutoff, clearCookies, clearCache in
                let sinceMs: Int64 = cutoff.map { Int64($0.timeIntervalSince1970 * 1000.0) } ?? 0
                prism_cef_runtime_clear_browsing_data_since(clearCookies, clearCache, sinceMs)
                return (clearedCookies: clearCookies, clearedCache: clearCache)
            },
            onClearDownloadsSince: { _ in
                let count = DownloadManager.shared.downloads.count
                DownloadManager.shared.clearCompletedDownloads()
                return count
            }
        )
        _ = applier.performExitCleanupIfConfigured()
    }

    private func subscribeToProfileNotifications() {
        let guestToken = NotificationCenter.default.addObserver(
            forName: BrowserProfileBroadcast.didRequestGuestWindowNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.prismNewIncognitoWindow(nil)
            }
        }
        observerBox.add(guestToken)

        let manageToken = NotificationCenter.default.addObserver(
            forName: BrowserProfileBroadcast.didRequestManageProfilesNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.prismOpenProfiles(nil)
            }
        }
        observerBox.add(manageToken)
    }

    private func subscribeToAppRelaunchNotifications() {
        let relaunchToken = NotificationCenter.default.addObserver(
            forName: .prismRequestAppRelaunch,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                _ = self?.relaunchAppPreservingSession()
            }
        }
        observerBox.add(relaunchToken)
    }

    // MARK: - AppKit Second-Line Guard Against Unexpected Chromium Native Windows

    /// Returns `true` if `window` is a known Prism-managed host window, managed CEF tab/popup/DevTools
    /// window, or Settings window.
    private static func isManagedHostOrCefWindow(
        _ window: NSWindow,
        managedWindows: Set<ObjectIdentifier>
    ) -> Bool {
        if managedWindows.contains(ObjectIdentifier(window)) {
            return true
        }
        if window.windowController is BrowserWindowController
            || window.windowController is SettingsWindowController
        {
            return true
        }
        if let rawIdentifier = window.identifier?.rawValue,
           rawIdentifier.hasPrefix("com.projectprism.cef.managed-")
           || rawIdentifier.localizedCaseInsensitiveContains("devtools")
        {
            return true
        }
        if window.title == "開發人員工具"
            || window.title.localizedCaseInsensitiveContains("DevTools")
        {
            return true
        }
        return false
    }

    /// Walks up the `NSWindow.parent` chain (bounded to 8 hops) to detect whether `window`
    /// is an owned child popup/dropdown/bubble of any managed Prism or CEF window (such as
    /// Chromium's `AutofillPopupViewViews`, `<select>` dropdowns, date pickers, tooltips,
    /// or Passkey/WebAuthn bubbles hosted over a managed tab or OAuth popup).
    private static func hasManagedAncestorWindow(
        _ window: NSWindow,
        managedWindows: Set<ObjectIdentifier>
    ) -> Bool {
        var current = window.parent
        var depth = 0
        while let ancestor = current, depth < 8 {
            if isManagedHostOrCefWindow(ancestor, managedWindows: managedWindows) {
                return true
            }
            current = ancestor.parent
            depth += 1
        }
        return false
    }

    /// Identifies rogue Chromium/CEF top-level native windows (e.g. Chrome Web Store
    /// `webstorePrivate` popups or extension-triggered Chrome frames) that bypass Prism's
    /// native AppKit `BrowserWindowController` shell, while strictly whitelisting Prism-managed
    /// windows, Settings, native panels, popovers, menus, input method overlays, and legitimate
    /// Chromium child popups (Autofill dropdowns, `<select>` menus, tooltips, permission bubbles)
    /// attached to managed CEF tabs, extension popups, or OAuth popups.
    public static func isUnexpectedChromiumWindow(
        _ window: NSWindow,
        managedWindows: Set<ObjectIdentifier> = []
    ) -> Bool {
        if isManagedHostOrCefWindow(window, managedWindows: managedWindows) {
            return false
        }
        if window is NSOpenPanel
            || window is NSSavePanel
            || window is NSColorPanel
            || window is NSFontPanel
        {
            return false
        }

        let className = NSStringFromClass(type(of: window))
        let isTopLevelChromeFrameClass =
            className.localizedCaseInsensitiveContains("BrowserNativeWidget")
            || className.localizedCaseInsensitiveContains("ChromeBrowserWindow")
            || className.localizedCaseInsensitiveContains("CefBrowserWindow")

        // Never suppress legitimate Chromium child dropdowns / Autofill popups / `<select>`
        // widgets / bubbles whose ancestor window is a Prism-managed host, Chrome tab,
        // OAuth popup (`com.projectprism.cef.managed-oauth-popup`), extension popup, or DevTools.
        if hasManagedAncestorWindow(window, managedWindows: managedWindows)
            && !isTopLevelChromeFrameClass
        {
            return false
        }

        // Chromium uses `NativeWidgetMacOverlayNSWindow` and borderless child `NSWindow`s for
        // transient in-page UI overlays (Autofill dropdowns, tooltips, bubbles, `<select>`).
        if className.localizedCaseInsensitiveContains("NativeWidgetMacOverlayNSWindow") {
            return false
        }
        if window.parent != nil
            && !window.styleMask.contains(.titled)
            && !isTopLevelChromeFrameClass
        {
            return false
        }

        let whitelistedTokens = [
            "NSPopoverWindow",
            "NSCarbonMenuWindow",
            "NSMenuWindow",
            "NSToolTip",
            "NSStatusBarWindow",
            "NSTextInput",
            "IMK",
            "BookmarkEditor",
            "FloatingPanel",
            "RedAction",
            "Prism",
        ]
        for token in whitelistedTokens where className.localizedCaseInsensitiveContains(token) {
            return false
        }

        let chromiumWindowTokens = [
            "BrowserNativeWidget",
            "NativeWidgetMacNSWindow",
            "ChromeBrowserWindow",
            "CefBrowserWindow",
            "BrowserFrameView",
            "Chrome",
        ]
        if chromiumWindowTokens.contains(where: { className.localizedCaseInsensitiveContains($0) }) {
            return true
        }

        if let contentView = window.contentView {
            let contentClassName = NSStringFromClass(type(of: contentView))
            let chromiumContentTokens = [
                "BridgedContentView",
                "BrowserRootView",
                "ChromeWebContentsView",
            ]
            if chromiumContentTokens.contains(where: { contentClassName.localizedCaseInsensitiveContains($0) }) {
                return true
            }
        }

        return false
    }

    private func installUnexpectedChromiumWindowGuard() {
        let observedNames: [Notification.Name] = [
            NSWindow.didBecomeKeyNotification,
            NSWindow.didBecomeMainNotification,
            NSWindow.didChangeOcclusionStateNotification,
        ]
        for name in observedNames {
            let token = NotificationCenter.default.addObserver(
                forName: name,
                object: nil,
                queue: .main
            ) { [weak self] note in
                guard let window = note.object as? NSWindow else { return }
                MainActor.assumeIsolated {
                    self?.suppressUnexpectedChromiumWindowIfNeeded(window)
                }
            }
            observerBox.add(token)
        }
    }

    private func suppressUnexpectedChromiumWindowIfNeeded(_ window: NSWindow) {
        let managedIDs = Set(windowManager.windowControllers.compactMap(\.window).map(ObjectIdentifier.init))
        guard Self.isUnexpectedChromiumWindow(window, managedWindows: managedIDs) else {
            return
        }
        let windowID = ObjectIdentifier(window)
        guard suppressedWindowIDs.insert(windowID).inserted else {
            return
        }
        // Hide immediately for zero visual flash, then defer `window.close()` to the next
        // main run-loop turn so we never synchronously destroy a Chromium `NativeWidgetMac`
        // inside `NativeWidgetMac::Show()` (`CHECK(weak_ptr)` -> EXC_BREAKPOINT / SIGTRAP).
        window.alphaValue = 0
        window.orderOut(nil)
        DispatchQueue.main.async { [weak self, weak window] in
            MainActor.assumeIsolated {
                if let window {
                    window.orderOut(nil)
                    window.close()
                }
                _ = self?.suppressedWindowIDs.remove(windowID)
            }
        }
    }

    // MARK: - Lossless Session-Preserving App Relaunch

    /// Persists all open non-incognito tabs, flags a one-shot session restore, schedules a
    /// detached relaunch of the running `.app` bundle after CEF process-singleton lock release,
    /// and cleanly terminates the current process so Chromium loads updated `--load-extension` dirs.
    ///
    /// Safely no-ops under test runners or when `bundlePath` is not an existing `.app` bundle.
    @discardableResult
    public func relaunchAppPreservingSession(
        bundlePath: String = Bundle.main.bundlePath,
        preferencesStore: UserDefaults? = .standard,
        terminateHandler: (@MainActor () -> Void)? = nil
    ) -> Bool {
        let isRunningUnderTests = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
            || NSClassFromString("XCTestCase") != nil

        let trimmedBundlePath = bundlePath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedBundlePath.isEmpty,
              trimmedBundlePath.hasSuffix(".app"),
              !trimmedBundlePath.contains("\0"),
              FileManager.default.fileExists(atPath: trimmedBundlePath)
        else {
            return false
        }

        if isRunningUnderTests && terminateHandler == nil {
            return false
        }

        if let preferencesStore, !(isRunningUnderTests && preferencesStore === UserDefaults.standard) {
            let persistedAny = persistLastSessionURLs(to: preferencesStore)
            if persistedAny {
                preferencesStore.set(true, forKey: Self.pendingRelaunchRestoreSessionDefaultsKey)
            } else {
                preferencesStore.removeObject(forKey: Self.pendingRelaunchRestoreSessionDefaultsKey)
            }
            preferencesStore.synchronize()
        }

        if !isRunningUnderTests {
            ChromeExtensionManager.shared.syncWithCefBridge()
        }

        if let terminateHandler {
            terminateHandler()
            return true
        }

        // Launch a detached helper passing `bundlePath` strictly via positional arg `$1`
        // (zero shell interpolation) after a brief delay so CEF releases its singleton lock first.
        let relauncher = Process()
        relauncher.executableURL = URL(fileURLWithPath: "/bin/sh")
        relauncher.arguments = [
            "-c",
            "sleep 0.45 && /usr/bin/open -n -- \"$1\"",
            "prism-relaunch",
            trimmedBundlePath,
        ]
        relauncher.standardInput = FileHandle.nullDevice
        relauncher.standardOutput = FileHandle.nullDevice
        relauncher.standardError = FileHandle.nullDevice

        do {
            try relauncher.run()
        } catch {
            preferencesStore?.removeObject(forKey: Self.pendingRelaunchRestoreSessionDefaultsKey)
            return false
        }

        NSApp?.terminate(nil)
        return true
    }

    // MARK: - Relaunch Callback Lifecycle & URL Validation

    private func registerRelaunchCallback() {
        let context = Unmanaged.passUnretained(self).toOpaque()
        prism_cef_runtime_set_relaunch_callback(Self.cefRelaunchCallback, context)
        relaunchCallbackRegistered.withLock { $0 = true }
    }

    private nonisolated func unregisterRelaunchCallback() {
        let wasRegistered = relaunchCallbackRegistered.withLock { isRegistered -> Bool in
            let previous = isRegistered
            isRegistered = false
            return previous
        }
        if wasRegistered {
            prism_cef_runtime_set_relaunch_callback(nil, nil)
        }
    }

    private static func validateRelaunchURL(_ rawURL: String?) -> String? {
        guard let trimmed = rawURL?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty
        else {
            return nil
        }

        // Reject any explicit non-http(s) scheme (e.g. `javascript:`, `file:`, `data:`, `vbscript:`)
        // before calling `AddressBarInputResolver.resolve`, which converts dangerous schemes into search URLs.
        let authorityEnd = trimmed.firstIndex(where: { $0 == "/" || $0 == "?" || $0 == "#" }) ?? trimmed.endIndex
        let prefixBeforePath = trimmed[..<authorityEnd]
        if let colonIndex = prefixBeforePath.firstIndex(of: ":") {
            let schemeOrHost = prefixBeforePath[..<colonIndex]
            let afterColon = trimmed[trimmed.index(after: colonIndex)...]
            let afterColonBeforePath = prefixBeforePath[prefixBeforePath.index(after: colonIndex)...]
            if afterColon.hasPrefix("//") {
                let scheme = schemeOrHost.lowercased()
                guard scheme == "http" || scheme == "https",
                      let parsed = URL(string: trimmed),
                      let host = parsed.host,
                      !host.isEmpty
                else {
                    return nil
                }
            } else {
                // Allow bare `host:port` (e.g. `localhost:3000/api`) while rejecting explicit non-http schemes.
                let isNumericPort = !afterColonBeforePath.isEmpty
                    && afterColonBeforePath.allSatisfy { $0.isASCII && $0.isNumber }
                guard isNumericPort else {
                    return nil
                }
            }
        }

        let resolved = AddressBarInputResolver.resolve(
            trimmed,
            searchEngine: SearchEnginePreference.load()
        )
        guard let parsed = URL(string: resolved),
              let scheme = parsed.scheme?.lowercased(),
              (scheme == "http" || scheme == "https"),
              let host = parsed.host,
              !host.isEmpty
        else {
            return nil
        }
        return parsed.absoluteString
    }

    // MARK: - App-level Fallback Menu Actions (when zero browser windows are open)

    @objc public func prismNewWindow(_ sender: Any?) {
        let controller = windowManager.openNewWindow(
            initialURL: AddressBarInputResolver.defaultHomeURL,
            show: true
        )
        controller.setRedActionPresenter(redActionPresenter)
    }

    @objc public func prismNewIncognitoWindow(_ sender: Any?) {
        let controller = windowManager.openNewIncognitoWindow(
            initialURL: AddressBarInputResolver.defaultHomeURL,
            show: true
        )
        controller.setRedActionPresenter(redActionPresenter)
    }

    @objc public func prismNewTab(_ sender: Any?) {
        prismNewWindow(sender)
    }

    @objc public func prismOpenSettings(_ sender: Any?) {
        _ = windowManager.openSettings(selecting: nil, show: true)
    }

    @objc public func prismOpenMigrationSettings(_ sender: Any?) {
        _ = windowManager.openSettings(selecting: .migration, show: true)
    }

    @objc public func prismOpenOraAI(_ sender: Any?) {
        if let active = windowManager.windowControllers.first(where: { $0.window?.isKeyWindow == true })
            ?? windowManager.windowControllers.last
        {
            active.prismOpenOraAI(sender)
            active.window?.makeKeyAndOrderFront(nil)
        } else {
            let controller = windowManager.openNewWindow(
                initialURL: AddressBarInputResolver.defaultHomeURL,
                show: true
            )
            controller.setRedActionPresenter(redActionPresenter)
            controller.prismOpenOraAI(sender)
        }
    }

    @objc public func prismOpenExtensionStore(_ sender: Any?) {
        if let active = windowManager.windowControllers.first(where: { $0.window?.isKeyWindow == true })
            ?? windowManager.windowControllers.last
        {
            active.prismOpenExtensionStore(sender)
            active.window?.makeKeyAndOrderFront(nil)
        } else {
            let controller = windowManager.openNewWindow(
                initialURL: ChromeExtensionManager.chromeWebStoreURLString,
                show: true
            )
            controller.setRedActionPresenter(redActionPresenter)
        }
    }

    @objc public func prismOpenProfiles(_ sender: Any?) {
        if let active = windowManager.windowControllers.first(where: { $0.window?.isKeyWindow == true })
            ?? windowManager.windowControllers.last
        {
            active.prismOpenProfiles(sender)
            active.window?.makeKeyAndOrderFront(nil)
        } else {
            _ = windowManager.openSettings(selecting: .migration, show: true)
        }
    }

    @objc public func prismEmergencyCancelAgent(_ sender: Any?) {
        for controller in windowManager.windowControllers {
            _ = controller.triggerEmergencyAgentCancel()
        }
        coreService.cancelActiveAgent()
    }
}
