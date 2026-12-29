import Foundation
import PrismAppCore
import PrismCoreService
import PrismSecurity
import Testing

@Suite("Settings Content & Site Permissions Applier Tests")
@MainActor
struct SettingsContentPermissionsTests {
    // MARK: - Chromium Content Setting & PDF Preference Mapping

    @Test("Five site permissions and PDF viewing mode map accurately to Chromium preference keys and codes")
    func cefPreferenceBatchMapsAllSitePermissionsAndPdfMode() throws {
        // Verify canonical Chromium ContentSetting numeric codes (allow=1, block=2, ask=3).
        #expect(CefContentSettingValue.allow.rawValue == 1)
        #expect(CefContentSettingValue.block.rawValue == 2)
        #expect(CefContentSettingValue.ask.rawValue == 3)
        #expect(ContentAndPermissionsApplier.cefContentSettingValue(for: .block) == 2)
        #expect(ContentAndPermissionsApplier.cefContentSettingValue(for: .ask) == 3)

        let suiteName = "com.projectprism.tests.content-perms.batch.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = BrowserPreferencesStore(userDefaults: defaults)
        let center = NotificationCenter()
        let applier = ContentAndPermissionsApplier(
            preferencesStore: store,
            notificationCenter: center
        )

        // Default state: all 5 permissions are `.ask` (3) and PDF opens in browser (`false`).
        let defaultBatch = applier.buildCefPreferenceBatch()
        #expect(defaultBatch.geolocationSetting == 3)
        #expect(defaultBatch.cameraSetting == 3)
        #expect(defaultBatch.microphoneSetting == 3)
        #expect(defaultBatch.notificationsSetting == 3)
        #expect(defaultBatch.clipboardSetting == 3)
        #expect(defaultBatch.alwaysOpenPdfExternally == false)
        #expect(defaultBatch.intPreferences == [
            "profile.default_content_setting_values.geolocation": 3,
            "profile.default_content_setting_values.media_stream_camera": 3,
            "profile.default_content_setting_values.media_stream_mic": 3,
            "profile.default_content_setting_values.notifications": 3,
            "profile.default_content_setting_values.clipboard": 3,
        ])
        #expect(defaultBatch.boolPreferences == [
            "plugins.always_open_pdf_externally": false,
        ])

        // Update mixed permissions and switch PDF mode to `.download`.
        BrowserPreferencesBroadcast.postSitePermissionsChanged(
            location: .block,
            camera: .ask,
            microphone: .block,
            notifications: .block,
            clipboard: .ask,
            center: center
        )
        BrowserPreferencesBroadcast.postContentPreferencesChanged(
            newTabUseAuroraBackground: true,
            newTabShowStatsCard: true,
            newTabShowQuickAccessCard: true,
            mediaAutoplayPolicy: .blockAudio,
            youtubeLive4xGuardEnabled: true,
            autoReaderModeEnabled: false,
            pdfViewingMode: .download,
            center: center
        )

        let updatedBatch = applier.buildCefPreferenceBatch()
        #expect(updatedBatch.geolocationSetting == 2)
        #expect(updatedBatch.cameraSetting == 3)
        #expect(updatedBatch.microphoneSetting == 2)
        #expect(updatedBatch.notificationsSetting == 2)
        #expect(updatedBatch.clipboardSetting == 3)
        #expect(updatedBatch.alwaysOpenPdfExternally == true)
        #expect(updatedBatch.intPreferences == [
            "profile.default_content_setting_values.geolocation": 2,
            "profile.default_content_setting_values.media_stream_camera": 3,
            "profile.default_content_setting_values.media_stream_mic": 2,
            "profile.default_content_setting_values.notifications": 2,
            "profile.default_content_setting_values.clipboard": 3,
        ])
        #expect(updatedBatch.boolPreferences == [
            "plugins.always_open_pdf_externally": true,
        ])

        // Switch PDF back to `.openInBrowser` and verify `alwaysOpenPdfExternally` reverts to `false`.
        BrowserPreferencesBroadcast.postContentPreferencesChanged(
            newTabUseAuroraBackground: true,
            newTabShowStatsCard: true,
            newTabShowQuickAccessCard: true,
            mediaAutoplayPolicy: .blockAudio,
            youtubeLive4xGuardEnabled: true,
            autoReaderModeEnabled: false,
            pdfViewingMode: .openInBrowser,
            center: center
        )
        #expect(applier.buildCefPreferenceBatch().alwaysOpenPdfExternally == false)
    }

    // MARK: - Media Autoplay Guard Script Generation

    @Test("Autoplay guard script generation handles allow, blockAudio, and blockAll policies cleanly")
    func autoplayGuardScriptMatchesAllThreePolicies() {
        let applier = ContentAndPermissionsApplier(
            preferencesStore: BrowserPreferencesStore(userDefaults: nil),
            notificationCenter: NotificationCenter()
        )

        // 1. `.allow` must return an empty string (zero injection overhead).
        let allowScript = applier.buildAutoplayGuardScript(policy: .allow)
        #expect(allowScript.isEmpty)

        // 2. `.blockAudio` hooks `HTMLMediaElement.prototype.play`, checks user gesture, and mutes/pauses audio.
        let blockAudioScript = applier.buildAutoplayGuardScript(policy: .blockAudio)
        #expect(!blockAudioScript.isEmpty)
        #expect(blockAudioScript.contains("window.__prismAutoplayPolicy = 'blockAudio'"))
        #expect(blockAudioScript.contains("HTMLMediaElement"))
        #expect(blockAudioScript.contains("this.muted = true"))
        #expect(blockAudioScript.contains("event.isTrusted"))
        #expect(blockAudioScript.contains("protocol === 'prism:'"))
        #expect(blockAudioScript.contains("protocol === 'chrome-extension:'"))

        // 3. `.blockAll` blocks all ungestured audio/video autoplay and rejects with NotAllowedError.
        let blockAllScript = applier.buildAutoplayGuardScript(policy: .blockAll)
        #expect(!blockAllScript.isEmpty)
        #expect(blockAllScript.contains("window.__prismAutoplayPolicy = 'blockAll'"))
        #expect(blockAllScript.contains("HTMLMediaElement"))
        #expect(blockAllScript.contains("NotAllowedError"))
        #expect(blockAllScript.contains("this.pause()"))
        #expect(blockAllScript != blockAudioScript)
    }

    // MARK: - Site Permission Per-Origin Override & Global Default Evaluation

    @Test("Site permission evaluator honors normalized per-origin overrides and falls back to global defaults")
    func evaluateSitePermissionSupportsOriginOverridesAndDefaults() {
        let center = NotificationCenter()
        let applier = ContentAndPermissionsApplier(
            preferencesStore: BrowserPreferencesStore(userDefaults: nil),
            notificationCenter: center
        )

        // Global defaults start as `.ask`.
        for kind in PrismSitePermissionKind.allCases {
            #expect(applier.evaluateSitePermission(kind, forOrigin: "https://meet.example.com") == .ask)
            #expect(applier.evaluateCefContentSetting(kind, forOrigin: "https://meet.example.com") == .ask)
        }

        // Change global camera default to `.block`, keeping location as `.ask`.
        BrowserPreferencesBroadcast.postSitePermissionsChanged(
            location: .ask,
            camera: .block,
            microphone: .ask,
            notifications: .block,
            clipboard: .ask,
            center: center
        )
        #expect(applier.evaluateSitePermission(.camera, forOrigin: "https://other.example.com") == .block)
        #expect(applier.evaluateCefContentSetting(.camera, forOrigin: "https://other.example.com") == .block)
        #expect(applier.evaluateSitePermission(.location, forOrigin: "https://other.example.com") == .ask)

        // Override camera to `.ask` specifically for `https://meet.example.com` (with mixed case & default port).
        applier.setSitePermissionOverride(.ask, for: .camera, origin: "HTTPS://MEET.Example.COM:443/room/42?x=1")
        #expect(applier.evaluateSitePermission(.camera, forOrigin: "https://meet.example.com") == .ask)
        #expect(applier.evaluateSitePermission(.camera, forOrigin: "https://meet.example.com./call") == .ask)
        // Non-default port is a distinct origin and MUST NOT inherit the `:443` override.
        #expect(applier.evaluateSitePermission(.camera, forOrigin: "https://meet.example.com:8443") == .block)
        // IPv6 origins normalize cleanly without double-bracketing.
        applier.setSitePermissionOverride(.ask, for: .camera, origin: "http://[::1]:8080/preview")
        #expect(applier.evaluateSitePermission(.camera, forOrigin: "http://[::1]:8080") == .ask)
        #expect(ContentAndPermissionsApplier.normalizedOrigin(from: "http://[::1]:80/test") == "http://[::1]")
        // Other permissions on the same origin still use global defaults.
        #expect(applier.evaluateSitePermission(.notifications, forOrigin: "https://meet.example.com") == .block)
        #expect(applier.evaluateSitePermission(.microphone, forOrigin: "https://meet.example.com") == .ask)

        // Malformed or empty origins safely fall back to global defaults.
        #expect(applier.evaluateSitePermission(.camera, forOrigin: "") == .block)
        #expect(applier.evaluateSitePermission(.location, forOrigin: "not-a-valid-origin") == .ask)

        // Clearing single override and clearing all overrides restores global defaults cleanly.
        applier.setSitePermissionOverride(nil, for: .camera, origin: "https://meet.example.com")
        #expect(applier.evaluateSitePermission(.camera, forOrigin: "https://meet.example.com") == .block)

        applier.setSitePermissionOverride(.block, for: .location, origin: "https://maps.example.com")
        #expect(applier.evaluateSitePermission(.location, forOrigin: "https://maps.example.com") == .block)
        applier.clearAllSitePermissionOverrides()
        #expect(applier.evaluateSitePermission(.location, forOrigin: "https://maps.example.com") == .ask)
    }

    // MARK: - Auto Reader Guard (Zero-AI, Scheme, Internal Page & Word Count)

    @Test("Auto reader guard strictly excludes disabled toggle, internal pages, non-http(s), short pages, and Zero-AI domains")
    func shouldTriggerAutoReaderEnforcesAllGuards() {
        @MainActor
        final class LivePolicyBox {
            var policy: SecurityPolicyConfig = .safeDefault
        }
        let policyBox = LivePolicyBox()
        let center = NotificationCenter()
        let applier = ContentAndPermissionsApplier(
            preferencesStore: BrowserPreferencesStore(userDefaults: nil),
            notificationCenter: center,
            zeroAiConfigPath: "",
            zeroAiPolicyProvider: { policyBox.policy }
        )

        // Disabled by default -> always false.
        #expect(applier.autoReaderModeEnabled == false)
        #expect(
            applier.shouldTriggerAutoReader(
                forURL: "https://swift.org/blog/swift-6-concurrency",
                isInternalPage: false,
                estimatedArticleWords: 1200
            ) == false
        )

        // Enable auto reader via broadcast.
        BrowserPreferencesBroadcast.postContentPreferencesChanged(
            newTabUseAuroraBackground: true,
            newTabShowStatsCard: true,
            newTabShowQuickAccessCard: true,
            mediaAutoplayPolicy: .blockAudio,
            youtubeLive4xGuardEnabled: true,
            autoReaderModeEnabled: true,
            pdfViewingMode: .openInBrowser,
            center: center
        )
        #expect(applier.autoReaderModeEnabled == true)

        // Regular long http(s) article -> allowed.
        #expect(
            applier.shouldTriggerAutoReader(
                forURL: "https://swift.org/blog/swift-6-concurrency",
                isInternalPage: false,
                estimatedArticleWords: 900
            ) == true
        )
        #expect(
            applier.shouldTriggerAutoReader(
                forURL: "http://example.org/long-essay",
                isInternalPage: false,
                estimatedArticleWords: ContentAndPermissionsApplier.defaultMinimumAutoReaderWordCount
            ) == true
        )

        // Too few words -> rejected.
        #expect(
            applier.shouldTriggerAutoReader(
                forURL: "https://swift.org/blog/short-note",
                isInternalPage: false,
                estimatedArticleWords: ContentAndPermissionsApplier.defaultMinimumAutoReaderWordCount - 1
            ) == false
        )

        // Internal pages -> rejected even with http(s) URL.
        #expect(
            applier.shouldTriggerAutoReader(
                forURL: "https://swift.org/blog/swift-6-concurrency",
                isInternalPage: true,
                estimatedArticleWords: 1500
            ) == false
        )

        // Non-http(s) schemes & malformed URLs -> rejected.
        let blockedSchemes = [
            "prism://settings/content",
            "prism://newtab",
            "about:blank",
            "file:///Users/test/article.html",
            "chrome-extension://abcdefghijklmnop/reader.html",
            "javascript:alert(1)",
            "data:text/html,<h1>Article</h1>",
            "",
        ]
        for nonHttpURL in blockedSchemes {
            #expect(
                applier.shouldTriggerAutoReader(
                    forURL: nonHttpURL,
                    isInternalPage: false,
                    estimatedArticleWords: 2000
                ) == false,
                "Expected non-http(s) URL to be excluded: \(nonHttpURL)"
            )
        }

        // Zero-AI sensitive domains (including URL-encoded path evasion) -> strictly excluded.
        let zeroAiURLs = [
            "https://www.chase.com/personal/banking/article",
            "https://www.cathaybk.com.tw/cathaybk/personal/news/detail",
            "https://dashboard.stripe.com/dashboard/reports",
            "https://stripe.com/%64ashboard/overview",
            "https://my.1password.com/vault/notes",
            "https://www.irs.gov/publications/p17",
        ]
        for sensitiveURL in zeroAiURLs {
            #expect(
                applier.shouldTriggerAutoReader(
                    forURL: sensitiveURL,
                    isInternalPage: false,
                    estimatedArticleWords: 2000
                ) == false,
                "Expected Zero-AI URL to be excluded from auto-reader: \(sensitiveURL)"
            )
        }

        // Respects Security Expert Mode allowlist when explicitly configured by user.
        policyBox.policy = SecurityPolicyConfig(
            zeroAiDomainsEnabled: true,
            userAllowlistDomains: ["www.chase.com"],
            redActionPolicy: .strict,
            crossPaneTaintTrackingEnabled: true,
            maxAgentSteps: 15,
            autoRevertMinutes: 30,
            autoRevertOnWindowClose: true
        )
        #expect(
            applier.shouldTriggerAutoReader(
                forURL: "https://www.chase.com/personal/banking/article",
                isInternalPage: false,
                estimatedArticleWords: 1200
            ) == true
        )
    }

    // MARK: - Notification-Driven Sync with SettingsViewModel & Zero-Leak RAII Verification

    @Test("SettingsViewModel broadcasts synchronize live with ContentAndPermissionsApplier and release observers cleanly on deinit")
    func notificationDrivenSyncAndZeroLeakDeinit() throws {
        let suiteName = "com.projectprism.tests.content-perms.sync.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let center = NotificationCenter()
        let coreService = PrismCoreService(dataDir: ":memory:")
        let settingsVM = SettingsViewModel(
            coreService: coreService,
            keychainStore: PrismKeychainStore(backend: InMemoryTestKeychainBackend()),
            authGate: LocalAuthGate(evaluator: StubHumanAuthEvaluator(outcome: .authenticated)),
            preferencesStore: defaults,
            notificationCenter: center
        )

        var appliedBatches: [CefContentPreferenceBatch] = []
        var autoplayEvents: [(MediaAutoplayPolicy, String)] = []
        var youtubeGuardEvents: [Bool] = []
        var autoReaderEvents: [Bool] = []
        var permissionSnapshots: [[PrismSitePermissionKind: SitePermissionPolicy]] = []

        weak var weakApplier: ContentAndPermissionsApplier?

        do {
            let applier = ContentAndPermissionsApplier(
                coreService: coreService,
                preferencesStore: BrowserPreferencesStore(userDefaults: defaults),
                notificationCenter: center
            )
            weakApplier = applier

            applier.onApplyCefPreferences = { batch in
                appliedBatches.append(batch)
            }
            applier.onAutoplayPolicyChanged = { policy, script in
                autoplayEvents.append((policy, script))
            }
            applier.onYoutubeLive4xGuardChanged = { enabled in
                youtubeGuardEvents.append(enabled)
            }
            applier.onAutoReaderModeChanged = { enabled in
                autoReaderEvents.append(enabled)
            }
            applier.onSitePermissionsChanged = { snapshot in
                permissionSnapshots.append(snapshot)
            }

            // Drive changes through the real SettingsViewModel setters.
            settingsVM.setMediaAutoplayPolicy(.blockAll)
            settingsVM.setPdfViewingMode(.download)
            settingsVM.setYoutubeLive4xGuardEnabled(false)
            settingsVM.setAutoReaderModeEnabled(true)
            settingsVM.setLocationPermission(.block)
            settingsVM.setClipboardPermission(.block)

            #expect(applier.mediaAutoplayPolicy == .blockAll)
            #expect(applier.pdfViewingMode == .download)
            #expect(applier.youtubeLive4xGuardEnabled == false)
            #expect(applier.autoReaderModeEnabled == true)
            #expect(applier.locationPermission == .block)
            #expect(applier.clipboardPermission == .block)
            #expect(applier.shouldActivateYoutubeLive4xGuard(forURL: "https://www.youtube.com/watch?v=live123") == false)

            #expect(autoplayEvents.count == 1)
            #expect(autoplayEvents.last?.0 == .blockAll)
            #expect(autoplayEvents.last?.1.contains("blockAll") == true)
            #expect(youtubeGuardEvents == [false])
            #expect(autoReaderEvents == [true])
            #expect(permissionSnapshots.count == 2)

            let finalBatch = try #require(appliedBatches.last)
            #expect(finalBatch.geolocationSetting == 2)
            #expect(finalBatch.clipboardSetting == 2)
            #expect(finalBatch.cameraSetting == 3)
            #expect(finalBatch.alwaysOpenPdfExternally == true)
        }

        // Applier must deallocate immediately with zero retain cycles.
        #expect(weakApplier == nil)

        // Further notifications MUST NOT invoke callbacks after deinit (RAII observer box cleanup).
        let batchCountAfterDeinit = appliedBatches.count
        let permissionCountAfterDeinit = permissionSnapshots.count
        settingsVM.setCameraPermission(.block)
        settingsVM.setPdfViewingMode(.openInBrowser)
        #expect(appliedBatches.count == batchCountAfterDeinit)
        #expect(permissionSnapshots.count == permissionCountAfterDeinit)
    }

    @Test("YouTube Live 4x Guard helper matches YouTube hosts only when enabled")
    func youtubeLive4xGuardHostMatching() {
        let center = NotificationCenter()
        let applier = ContentAndPermissionsApplier(
            preferencesStore: BrowserPreferencesStore(userDefaults: nil),
            notificationCenter: center
        )

        #expect(applier.youtubeLive4xGuardEnabled == true)
        #expect(applier.shouldActivateYoutubeLive4xGuard(forURL: "https://www.youtube.com/watch?v=abc") == true)
        #expect(applier.shouldActivateYoutubeLive4xGuard(forURL: "https://m.youtube.com/live/xyz") == true)
        #expect(applier.shouldActivateYoutubeLive4xGuard(forURL: "https://youtu.be/abc123") == true)
        #expect(applier.shouldActivateYoutubeLive4xGuard(forURL: "https://www.youtube-nocookie.com/embed/abc") == true)
        #expect(applier.shouldActivateYoutubeLive4xGuard(forURL: "https://notyoutube.com/watch?v=abc") == false)
        #expect(applier.shouldActivateYoutubeLive4xGuard(forURL: "prism://settings/content") == false)

        BrowserPreferencesBroadcast.postContentPreferencesChanged(
            newTabUseAuroraBackground: true,
            newTabShowStatsCard: true,
            newTabShowQuickAccessCard: true,
            mediaAutoplayPolicy: .blockAudio,
            youtubeLive4xGuardEnabled: false,
            autoReaderModeEnabled: false,
            center: center
        )
        #expect(applier.shouldActivateYoutubeLive4xGuard(forURL: "https://www.youtube.com/watch?v=abc") == false)
    }
}
