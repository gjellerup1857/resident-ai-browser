import Foundation
import PrismAppCore
import Testing

@Suite("Startup & Chrome Settings Applier Tests")
@MainActor
struct SettingsStartupChromeTests {
    private func makeIsolatedUserDefaults() throws -> (suiteName: String, defaults: UserDefaults) {
        let suiteName = "com.projectprism.tests.startup-chrome.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        return (suiteName, defaults)
    }

    // MARK: - Cold Start URL Resolution

    @Test("Cold start .newTab always resolves to prism://newtab regardless of saved session")
    func coldStartNewTabMode() {
        let center = NotificationCenter()
        let applier = StartupAndChromeApplier(preferencesStore: nil, notificationCenter: center)

        #expect(applier.startupBehavior == .newTab)
        #expect(applier.resolveColdStartURLs(savedSessionURLs: [
            "https://example.com",
            "https://swift.org",
        ]) == ["prism://newtab"])
    }

    @Test("Cold start .continueWhereLeftOff sanitizes saved session URLs and falls back when empty or all unsafe")
    func coldStartContinueWhereLeftOffSanitizesAndFallsBack() throws {
        let (suiteName, defaults) = try makeIsolatedUserDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let prefs = BrowserPreferencesStore(userDefaults: defaults)
        prefs.saveStartupBehavior(.continueWhereLeftOff)

        let center = NotificationCenter()
        let applier = StartupAndChromeApplier(preferencesStore: defaults, notificationCenter: center)

        #expect(applier.startupBehavior == .continueWhereLeftOff)

        let resolved = applier.resolveColdStartURLs(savedSessionURLs: [
            "https://swift.org/documentation",
            "javascript:alert(1)",
            "file:///etc/passwd",
            "data:text/html,<script>alert(1)</script>",
            "vbscript:msgbox(1)",
            "github.com/apple/swift",
            "localhost:3000/api",
            "prism://settings/appearance",
            "not a valid url query",
            "https://evil.example/\r\nInjected: 1",
        ])
        #expect(resolved == [
            "https://swift.org/documentation",
            "https://github.com/apple/swift",
            "http://localhost:3000/api",
            "prism://settings/appearance",
        ])

        // Empty or entirely unsafe saved session must fall back to prism://newtab.
        #expect(applier.resolveColdStartURLs(savedSessionURLs: []) == ["prism://newtab"])
        #expect(applier.resolveColdStartURLs(savedSessionURLs: [
            "javascript:void(0)",
            "file:///Users/secret",
            "data:text/plain,hello",
            "about:blank",
        ]) == ["prism://newtab"])
    }

    @Test("Cold start .specificPages filters dangerous schemes and updates live via didChangeStartupBehaviorNotification")
    func coldStartSpecificPagesFilteringAndNotificationSync() {
        let center = NotificationCenter()
        var capturedBehavior: StartupPageBehavior?
        var capturedURLs: [String] = []

        let applier = StartupAndChromeApplier(
            preferencesStore: nil,
            notificationCenter: center,
            hooks: ChromeHooks(
                onApplyStartupBehavior: { behavior, urls in
                    capturedBehavior = behavior
                    capturedURLs = urls
                }
            )
        )

        BrowserPreferencesBroadcast.postStartupBehaviorChanged(
            behavior: .specificPages,
            specificURLs: [
                "https://news.ycombinator.com",
                "JAVASCRIPT:alert(document.cookie)",
                "file:///etc/hosts",
                "data:text/html,<h1>x</h1>",
                "127.0.0.1:8080/health",
                "example.org",
            ],
            center: center
        )

        #expect(applier.startupBehavior == .specificPages)
        #expect(capturedBehavior == .specificPages)
        #expect(capturedURLs.count == 6)

        let resolved = applier.resolveColdStartURLs(savedSessionURLs: ["https://ignored.example.com"])
        #expect(resolved == [
            "https://news.ycombinator.com",
            "http://127.0.0.1:8080/health",
            "https://example.org",
        ])

        // All unsafe specific pages must fall back safely to prism://newtab.
        BrowserPreferencesBroadcast.postStartupBehaviorChanged(
            behavior: .specificPages,
            specificURLs: [
                "javascript:alert(1)",
                "file:///etc/passwd",
                "data:text/html,boom",
                "blob:https://example.com/1234",
            ],
            center: center
        )
        #expect(applier.resolveColdStartURLs(savedSessionURLs: []) == ["prism://newtab"])
    }

    // MARK: - Home Button Destination Resolution

    @Test("Home destination resolves .newTab, valid http(s) .customURL, and rejects unsafe schemes")
    func homeDestinationResolutionAndSafetyFallback() {
        let center = NotificationCenter()
        var lastDestination: HomeButtonDestination?
        var lastResolvedURL: String?

        let applier = StartupAndChromeApplier(
            preferencesStore: nil,
            notificationCenter: center,
            hooks: ChromeHooks(
                onApplyHomeButtonDestination: { destination, resolvedURL in
                    lastDestination = destination
                    lastResolvedURL = resolvedURL
                }
            )
        )

        #expect(applier.resolveHomeDestinationURL() == "prism://newtab")

        // Valid explicit https URL.
        BrowserPreferencesBroadcast.postHomeButtonDestinationChanged(
            destination: .customURL,
            customURL: "https://duckduckgo.com",
            center: center
        )
        #expect(applier.homeButtonDestination == .customURL)
        #expect(applier.resolveHomeDestinationURL() == "https://duckduckgo.com")
        #expect(lastDestination == .customURL)
        #expect(lastResolvedURL == "https://duckduckgo.com")

        // Bare domain normalizes to https://.
        BrowserPreferencesBroadcast.postHomeButtonDestinationChanged(
            destination: .customURL,
            customURL: "developer.apple.com/documentation",
            center: center
        )
        #expect(applier.resolveHomeDestinationURL() == "https://developer.apple.com/documentation")

        // Dangerous or non-http(s) schemes must fall back to prism://newtab.
        for unsafeURL in [
            "",
            "   ",
            "javascript:alert(1)",
            "file:///etc/passwd",
            "data:text/html,<script>1</script>",
            "vbscript:msgbox(1)",
            "ftp://files.example.com",
            "prism://settings",
            "free text search query",
        ] {
            BrowserPreferencesBroadcast.postHomeButtonDestinationChanged(
                destination: .customURL,
                customURL: unsafeURL,
                center: center
            )
            #expect(
                applier.resolveHomeDestinationURL() == "prism://newtab",
                "Unsafe custom home URL should fall back to prism://newtab: \(unsafeURL)"
            )
        }

        // Switching back to .newTab ignores any stored custom URL.
        BrowserPreferencesBroadcast.postHomeButtonDestinationChanged(
            destination: .newTab,
            customURL: "https://duckduckgo.com",
            center: center
        )
        #expect(applier.resolveHomeDestinationURL() == "prism://newtab")
        #expect(lastDestination == .newTab)
        #expect(lastResolvedURL == "prism://newtab")
    }

    // MARK: - Side Panel Display Behavior & Position

    @Test("Side panel visibility covers .always, .onHover, and .never across open and hover states")
    func sidePanelThreeBehaviorsAndPositionUpdates() {
        let center = NotificationCenter()
        var recordedSidePanelUpdates: [(SidePanelDisplayBehavior, SidePanelPosition)] = []

        let applier = StartupAndChromeApplier(
            preferencesStore: nil,
            notificationCenter: center,
            hooks: ChromeHooks(
                onApplySidePanelPreferences: { behavior, position in
                    recordedSidePanelUpdates.append((behavior, position))
                }
            )
        )

        // Default: .always on .right
        #expect(applier.sidePanelDisplayBehavior == .always)
        #expect(applier.sidePanelPosition == .right)
        #expect(applier.effectiveSidePanelVisibility(isPanelOpen: false, isHoveringEdge: false) == true)
        #expect(applier.effectiveSidePanelVisibility(isPanelOpen: false, isHoveringEdge: true) == true)
        #expect(applier.effectiveSidePanelVisibility(isPanelOpen: true, isHoveringEdge: false) == true)
        #expect(applier.effectiveSidePanelVisibility(isPanelOpen: true, isHoveringEdge: true) == true)

        // Switch to .onHover on .left
        BrowserPreferencesBroadcast.postSidePanelPreferencesChanged(
            displayBehavior: .onHover,
            position: .left,
            center: center
        )
        #expect(applier.sidePanelDisplayBehavior == .onHover)
        #expect(applier.sidePanelPosition == .left)
        #expect(applier.effectiveSidePanelVisibility(isPanelOpen: false, isHoveringEdge: false) == false)
        #expect(applier.effectiveSidePanelVisibility(isPanelOpen: false, isHoveringEdge: true) == true)
        #expect(applier.effectiveSidePanelVisibility(isPanelOpen: true, isHoveringEdge: false) == true)
        #expect(applier.effectiveSidePanelVisibility(isPanelOpen: true, isHoveringEdge: true) == true)

        // Switch to .never
        BrowserPreferencesBroadcast.postSidePanelPreferencesChanged(
            displayBehavior: .never,
            position: .right,
            center: center
        )
        #expect(applier.sidePanelDisplayBehavior == .never)
        #expect(applier.sidePanelPosition == .right)
        #expect(applier.effectiveSidePanelVisibility(isPanelOpen: false, isHoveringEdge: false) == false)
        #expect(applier.effectiveSidePanelVisibility(isPanelOpen: false, isHoveringEdge: true) == false)
        #expect(applier.effectiveSidePanelVisibility(isPanelOpen: true, isHoveringEdge: false) == false)
        #expect(applier.effectiveSidePanelVisibility(isPanelOpen: true, isHoveringEdge: true) == false)

        #expect(recordedSidePanelUpdates.count == 2)
        #expect(recordedSidePanelUpdates[0].0 == .onHover)
        #expect(recordedSidePanelUpdates[0].1 == .left)
        #expect(recordedSidePanelUpdates[1].0 == .never)
        #expect(recordedSidePanelUpdates[1].1 == .right)
    }

    // MARK: - Bookmarks Bar Display Mode

    @Test("Bookmarks bar visibility covers .always, .newTabOnly, and .never with live broadcast updates")
    func bookmarksBarThreeModes() {
        let center = NotificationCenter()
        var appliedModes: [BookmarksBarDisplayMode] = []

        let applier = StartupAndChromeApplier(
            preferencesStore: nil,
            notificationCenter: center,
            hooks: ChromeHooks(
                onApplyBookmarksBarDisplayMode: { mode in
                    appliedModes.append(mode)
                }
            )
        )

        // Default is .newTabOnly
        #expect(applier.bookmarksBarDisplayMode == .newTabOnly)
        #expect(applier.effectiveBookmarksBarVisible(isActiveTabNewTab: true) == true)
        #expect(applier.effectiveBookmarksBarVisible(isActiveTabNewTab: false) == false)

        // .always
        BraveAppearanceBroadcast.postBookmarksBarDisplayModeChanged(.always, center: center)
        #expect(applier.bookmarksBarDisplayMode == .always)
        #expect(applier.effectiveBookmarksBarVisible(isActiveTabNewTab: true) == true)
        #expect(applier.effectiveBookmarksBarVisible(isActiveTabNewTab: false) == true)

        // .never
        BraveAppearanceBroadcast.postBookmarksBarDisplayModeChanged(.never, center: center)
        #expect(applier.bookmarksBarDisplayMode == .never)
        #expect(applier.effectiveBookmarksBarVisible(isActiveTabNewTab: true) == false)
        #expect(applier.effectiveBookmarksBarVisible(isActiveTabNewTab: false) == false)

        #expect(appliedModes == [.always, .never])
    }

    // MARK: - Theme, Toolbar Toggles & RAII Zero-Leak Observer Lifecycle

    @Test("Theme and all toolbar button broadcasts invoke ChromeHooks and stop cleanly after deinit")
    func themeToolbarBroadcastsAndObserverCleanupOnDeinit() {
        let center = NotificationCenter()
        var themeChanges: [BrowserThemeMode] = []
        var tabSearchChanges: [Bool] = []
        var homeButtonChanges: [Bool] = []
        var allBookmarksChanges: [Bool] = []
        var toolbarButtonsChanges: [(Bool, Bool)] = []

        do {
            let applier = StartupAndChromeApplier(
                preferencesStore: nil,
                notificationCenter: center,
                hooks: ChromeHooks(
                    onApplyThemeMode: { themeChanges.append($0) },
                    onApplyShowTabSearchButton: { tabSearchChanges.append($0) },
                    onApplyShowHomeButton: { homeButtonChanges.append($0) },
                    onApplyShowAllBookmarksButton: { allBookmarksChanges.append($0) },
                    onApplyToolbarButtonsVisibility: { showAi, showRecorder in
                        toolbarButtonsChanges.append((showAi, showRecorder))
                    }
                )
            )

            BrowserPreferencesBroadcast.postThemeModeChanged(.dark, center: center)
            BraveAppearanceBroadcast.postShowTabSearchButtonChanged(false, center: center)
            BraveAppearanceBroadcast.postShowHomeButtonChanged(true, center: center)
            BrowserPreferencesBroadcast.postShowAllBookmarksButtonChanged(false, center: center)
            BrowserPreferencesBroadcast.postToolbarButtonsVisibilityChanged(
                showAiToolboxButton: false,
                showWorkflowRecorderButton: true,
                center: center
            )

            #expect(applier.themeMode == .dark)
            #expect(applier.showTabSearchButton == false)
            #expect(applier.showHomeButton == true)
            #expect(applier.showAllBookmarksButton == false)
            #expect(applier.showAiToolboxButton == false)
            #expect(applier.showWorkflowRecorderButton == true)
        }

        // After `applier` deallocates, RAII observer box must have removed all observers.
        BrowserPreferencesBroadcast.postThemeModeChanged(.light, center: center)
        BraveAppearanceBroadcast.postShowTabSearchButtonChanged(true, center: center)
        BraveAppearanceBroadcast.postShowHomeButtonChanged(false, center: center)
        BrowserPreferencesBroadcast.postShowAllBookmarksButtonChanged(true, center: center)
        BrowserPreferencesBroadcast.postToolbarButtonsVisibilityChanged(
            showAiToolboxButton: true,
            showWorkflowRecorderButton: false,
            center: center
        )

        #expect(themeChanges == [.dark])
        #expect(tabSearchChanges == [false])
        #expect(homeButtonChanges == [true])
        #expect(allBookmarksChanges == [false])
        #expect(toolbarButtonsChanges.count == 1)
        #expect(toolbarButtonsChanges[0].0 == false)
        #expect(toolbarButtonsChanges[0].1 == true)
    }

    @Test("Initialization restores persisted UserDefaults and applyCurrentState dispatches every ChromeHook")
    func persistedDefaultsAndApplyCurrentState() throws {
        let (suiteName, defaults) = try makeIsolatedUserDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let prefs = BrowserPreferencesStore(userDefaults: defaults)
        prefs.saveStartupBehavior(.specificPages)
        prefs.saveStringArray(["https://swift.org"], forKey: BrowserPreferencesStore.Keys.startupSpecificURLs)
        prefs.saveThemeMode(.dark)
        prefs.saveHomeButtonDestination(.customURL)
        prefs.saveString("https://example.com", forKey: BrowserPreferencesStore.Keys.homeButtonCustomURL)
        defaults.set(BookmarksBarDisplayMode.always.rawValue, forKey: "com.projectprism.browser.bookmarksBarDisplayMode")
        prefs.saveSidePanelDisplayBehavior(.onHover)
        prefs.saveSidePanelPosition(.left)
        defaults.set(false, forKey: "com.projectprism.browser.showTabSearchButton")
        defaults.set(true, forKey: "com.projectprism.browser.showHomeButton")
        prefs.saveShowAllBookmarksButton(false)
        prefs.saveShowAiToolboxButton(false)
        prefs.saveShowWorkflowRecorderButton(false)

        var invokedHooks = 0
        let applier = StartupAndChromeApplier(
            preferencesStore: defaults,
            notificationCenter: NotificationCenter(),
            hooks: ChromeHooks(
                onApplyStartupBehavior: { behavior, urls in
                    #expect(behavior == .specificPages)
                    #expect(urls == ["https://swift.org"])
                    invokedHooks += 1
                },
                onApplyThemeMode: { mode in
                    #expect(mode == .dark)
                    invokedHooks += 1
                },
                onApplyHomeButtonDestination: { destination, resolvedURL in
                    #expect(destination == .customURL)
                    #expect(resolvedURL == "https://example.com")
                    invokedHooks += 1
                },
                onApplyBookmarksBarDisplayMode: { mode in
                    #expect(mode == .always)
                    invokedHooks += 1
                },
                onApplySidePanelPreferences: { behavior, position in
                    #expect(behavior == .onHover)
                    #expect(position == .left)
                    invokedHooks += 1
                },
                onApplyShowTabSearchButton: { visible in
                    #expect(visible == false)
                    invokedHooks += 1
                },
                onApplyShowHomeButton: { visible in
                    #expect(visible == true)
                    invokedHooks += 1
                },
                onApplyShowAllBookmarksButton: { visible in
                    #expect(visible == false)
                    invokedHooks += 1
                },
                onApplyToolbarButtonsVisibility: { showAi, showRecorder in
                    #expect(showAi == false)
                    #expect(showRecorder == false)
                    invokedHooks += 1
                }
            )
        )

        applier.applyCurrentState()
        #expect(invokedHooks == 9)
    }

    @Test("Explicit invalidate removes observers and legacy side panel feature toggle stays synchronized")
    func explicitInvalidateAndLegacySidePanelToggle() {
        let center = NotificationCenter()
        var sidePanelEvents: [SidePanelDisplayBehavior] = []

        let applier = StartupAndChromeApplier(
            preferencesStore: nil,
            notificationCenter: center,
            hooks: ChromeHooks(
                onApplySidePanelPreferences: { behavior, _ in
                    sidePanelEvents.append(behavior)
                }
            )
        )

        SidePanelPreferencesBroadcast.postFeatureEnabledChanged(false, center: center)
        #expect(applier.sidePanelDisplayBehavior == .never)
        #expect(applier.effectiveSidePanelVisibility(isPanelOpen: true, isHoveringEdge: true) == false)

        SidePanelPreferencesBroadcast.postFeatureEnabledChanged(true, center: center)
        #expect(applier.sidePanelDisplayBehavior == .always)
        #expect(applier.effectiveSidePanelVisibility(isPanelOpen: false, isHoveringEdge: false) == true)

        applier.invalidate()
        SidePanelPreferencesBroadcast.postFeatureEnabledChanged(false, center: center)
        #expect(applier.sidePanelDisplayBehavior == .always)
        #expect(sidePanelEvents == [.never, .always])
    }
}
