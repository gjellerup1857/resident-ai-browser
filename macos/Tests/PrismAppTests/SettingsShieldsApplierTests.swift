import Foundation
import PrismAppCore
import PrismCoreService
import Testing

@Suite("ShieldsPolicyApplier Unit Tests")
@MainActor
struct SettingsShieldsApplierTests {
    // MARK: - Helpers

    private func makeIsolatedApplier(
        center: NotificationCenter = NotificationCenter(),
        sessionSeed: UInt64 = 0x1234_5678_9ABC_DEF0
    ) -> ShieldsPolicyApplier {
        ShieldsPolicyApplier(
            preferencesStore: BrowserPreferencesStore(userDefaults: nil),
            notificationCenter: center,
            sessionSeed: sessionSeed
        )
    }

    // MARK: - Default State & Persisted Loading

    @Test("Loads safe-by-default Shields preferences when isolated store is empty")
    func loadsSafeDefaultsWhenStoreIsEmpty() {
        let applier = makeIsolatedApplier()

        #expect(applier.defaultShieldLevel == .standard)
        #expect(applier.httpsUpgradeLevel == .standard)
        #expect(applier.fingerprintingBlockingLevel == .standard)
        #expect(applier.cookieBlockingLevel == "僅封鎖跨網站")
        #expect(applier.cookieBlockingPolicy == .blockThirdParty)
        #expect(applier.blockScriptsByDefault == false)
        #expect(applier.blockSocialEmbeds == true)
        #expect(applier.blockSocialWidgets == true)
    }

    @Test("Loads persisted Shields preferences from UserDefaults suite")
    func loadsPersistedPreferencesFromUserDefaults() throws {
        let suiteName = "com.projectprism.tests.shields-applier.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = BrowserPreferencesStore(userDefaults: defaults)
        defaults.set("aggressive", forKey: "com.projectprism.browser.defaultShieldLevel")
        store.saveHttpsUpgradeLevel(.strict)
        store.saveFingerprintingBlockingLevel(.strict)
        defaults.set("封鎖全部", forKey: "com.projectprism.browser.cookieBlockingLevel")
        store.saveBool(true, forKey: BrowserPreferencesStore.Keys.blockScriptsByDefault)
        store.saveBool(false, forKey: BrowserPreferencesStore.Keys.blockSocialEmbeds)

        let applier = ShieldsPolicyApplier(
            preferencesStore: store,
            notificationCenter: NotificationCenter(),
            sessionSeed: 42
        )

        #expect(applier.defaultShieldLevel == .aggressive)
        #expect(applier.httpsUpgradeLevel == .strict)
        #expect(applier.fingerprintingBlockingLevel == .strict)
        #expect(applier.cookieBlockingPolicy == .blockAll)
        #expect(applier.blockScriptsByDefault == true)
        #expect(applier.blockSocialEmbeds == false)
    }

    // MARK: - HTTPS Upgrade & Private Network Exemptions

    @Test("HTTPS upgrade disabled allows public http:// URLs untouched")
    func httpsUpgradeDisabledAllowsPublicHttp() {
        let center = NotificationCenter()
        let applier = makeIsolatedApplier(center: center)

        BrowserPreferencesBroadcast.postShieldsPreferencesChanged(
            httpsUpgradeLevel: .disabled,
            fingerprintingBlockingLevel: .standard,
            cookieBlockingLevel: "僅封鎖跨網站",
            blockScriptsByDefault: false,
            blockSocialEmbeds: true,
            center: center
        )

        let decision = applier.evaluateHttpsUpgrade(for: "http://example.com/news?id=1")
        #expect(decision.action == .allow)
        #expect(decision.upgradedURL == nil)
    }

    @Test("HTTPS upgrade standard upgrades public http:// and strips default port 80 while keeping custom ports")
    func httpsUpgradeStandardUpgradesPublicUrls() {
        let applier = makeIsolatedApplier()

        let basic = applier.evaluateHttpsUpgrade(for: "http://example.com/articles/42?lang=zh#top")
        #expect(basic.action == .upgrade)
        #expect(basic.upgradedURL == "https://example.com/articles/42?lang=zh#top")

        let port80 = applier.evaluateHttpsUpgrade(for: "http://example.com:80/login")
        #expect(port80.action == .upgrade)
        #expect(port80.upgradedURL == "https://example.com/login")

        let customPort = applier.evaluateHttpsUpgrade(for: "http://example.com:8443/api")
        #expect(customPort.action == .upgrade)
        #expect(customPort.upgradedURL == "https://example.com:8443/api")

        // Non-RFC1918 public IP boundaries adjacent to 172.16.0.0/12 must still upgrade.
        let public172Low = applier.evaluateHttpsUpgrade(for: "http://172.15.255.1/")
        #expect(public172Low.action == .upgrade)
        #expect(public172Low.upgradedURL == "https://172.15.255.1/")

        let public172High = applier.evaluateHttpsUpgrade(for: "http://172.32.0.1/")
        #expect(public172High.action == .upgrade)
        #expect(public172High.upgradedURL == "https://172.32.0.1/")

        // Already-https and internal schemes pass through untouched.
        #expect(applier.evaluateHttpsUpgrade(for: "https://example.com").action == .allow)
        #expect(applier.evaluateHttpsUpgrade(for: "prism://settings/shields").action == .allow)
        #expect(applier.evaluateHttpsUpgrade(for: "chrome-extension://abcdefghijklmnop/popup.html").action == .allow)
    }

    @Test("HTTPS upgrade strictly exempts localhost, 127.0.0.1, [::1], RFC1918 private ranges, and .local")
    func httpsUpgradeExemptsLocalAndPrivateNetworks() {
        let center = NotificationCenter()
        let applier = makeIsolatedApplier(center: center)

        // Verify exemptions hold even in `.strict` mode.
        BrowserPreferencesBroadcast.postShieldsPreferencesChanged(
            httpsUpgradeLevel: .strict,
            fingerprintingBlockingLevel: .standard,
            cookieBlockingLevel: "僅封鎖跨網站",
            blockScriptsByDefault: false,
            blockSocialEmbeds: true,
            center: center
        )

        let exemptURLs: [String] = [
            "http://localhost:3000/app",
            "http://api.localhost:8080/v1",
            "http://127.0.0.1:9222/json",
            "http://127.0.1.5/health",
            "http://[::1]:5173/",
            "http://[0:0:0:0:0:0:0:1]/debug",
            "http://10.0.0.1/router",
            "http://10.255.255.254/",
            "http://172.16.0.1/internal",
            "http://172.31.255.254/admin",
            "http://192.168.0.1/",
            "http://192.168.1.42:8080/dashboard",
            "http://169.254.169.254/latest/meta-data",
            "http://printer.local/status",
            "http://my-macbook.local.:8000/",
            "http://[fd12:3456:789a::1]/",
            "http://[fe80::1]/",
            "http://[::ffff:192.168.1.10]/",
            "http://[::ffff:127.0.0.1]:8000/",
        ]

        for url in exemptURLs {
            let decision = applier.evaluateHttpsUpgrade(for: url)
            #expect(decision.action == .allow, "Expected private/local URL to bypass HTTPS upgrade: \(url)")
            #expect(decision.upgradedURL == nil, "Expected nil upgradedURL for private/local URL: \(url)")
        }
    }

    @Test("HTTPS upgrade strict prompts before downgrade on retry whereas standard falls back to allow")
    func httpsUpgradeStrictPromptsOnDowngradeRetry() {
        let center = NotificationCenter()
        let applier = makeIsolatedApplier(center: center)
        let legacyURL = "http://legacy-only.example.org/docs"

        // Standard mode: first attempt upgrades; downgrade retry falls back to `.allow`.
        let stdFirst = applier.evaluateHttpsUpgrade(for: legacyURL)
        #expect(stdFirst.action == .upgrade)
        #expect(stdFirst.upgradedURL == "https://legacy-only.example.org/docs")

        let stdRetry = applier.evaluateHttpsUpgrade(for: legacyURL, isDowngradeRetry: true)
        #expect(stdRetry.action == .allow)
        #expect(stdRetry.upgradedURL == nil)

        // Switch to strict mode.
        BrowserPreferencesBroadcast.postShieldsPreferencesChanged(
            httpsUpgradeLevel: .strict,
            fingerprintingBlockingLevel: .standard,
            cookieBlockingLevel: "僅封鎖跨網站",
            blockScriptsByDefault: false,
            blockSocialEmbeds: true,
            center: center
        )

        // Strict mode first attempt upgrades.
        let strictFirst = applier.evaluateHttpsUpgrade(for: legacyURL)
        #expect(strictFirst.action == .upgrade)
        #expect(strictFirst.upgradedURL == "https://legacy-only.example.org/docs")

        // Strict mode explicit downgrade retry prompts user confirmation.
        let strictExplicitRetry = applier.evaluateHttpsUpgrade(for: legacyURL, isDowngradeRetry: true)
        #expect(strictExplicitRetry.action == .promptBeforeDowngrade)
        #expect(strictExplicitRetry.upgradedURL == "https://legacy-only.example.org/docs")

        // Strict mode stateful failure tracking triggers `.promptBeforeDowngrade` via single-argument API.
        applier.markHttpsUpgradeFailed(for: legacyURL)
        let strictTrackedRetry = applier.evaluateHttpsUpgrade(for: legacyURL)
        #expect(strictTrackedRetry.action == .promptBeforeDowngrade)
        #expect(strictTrackedRetry.upgradedURL == "https://legacy-only.example.org/docs")

        // Clearing recorded failure returns to normal `.upgrade`.
        applier.clearHttpsUpgradeFailure(for: legacyURL)
        #expect(applier.evaluateHttpsUpgrade(for: legacyURL).action == .upgrade)
    }

    // MARK: - Chromium Cookie & JavaScript Prefs Mapping

    @Test("Maps cookieBlockingLevel and blockScriptsByDefault accurately to Chromium preferences")
    func mapsCookieAndJavascriptPreferencesAccurately() {
        let center = NotificationCenter()
        let applier = makeIsolatedApplier(center: center)

        // Default: blockThirdParty + scripts allowed -> (1, 1, 1)
        let defaultPrefs = applier.buildCefShieldsPreferences()
        #expect(defaultPrefs.cookieControlsMode == 1)
        #expect(defaultPrefs.defaultCookiesSetting == 1)
        #expect(defaultPrefs.defaultJavascriptSetting == 1)

        // Allow all cookies + scripts allowed -> (0, 1, 1)
        BrowserPreferencesBroadcast.postShieldsPreferencesChanged(
            httpsUpgradeLevel: .standard,
            fingerprintingBlockingLevel: .standard,
            cookieBlockingLevel: "允許全部",
            blockScriptsByDefault: false,
            blockSocialEmbeds: true,
            center: center
        )
        let allowPrefs = applier.buildCefShieldsPreferences()
        #expect(allowPrefs.cookieControlsMode == 0)
        #expect(allowPrefs.defaultCookiesSetting == 1)
        #expect(allowPrefs.defaultJavascriptSetting == 1)

        // Block all cookies + block scripts -> (1, 2, 2)
        BrowserPreferencesBroadcast.postShieldsPreferencesChanged(
            httpsUpgradeLevel: .standard,
            fingerprintingBlockingLevel: .standard,
            cookieBlockingLevel: "封鎖全部",
            blockScriptsByDefault: true,
            blockSocialEmbeds: true,
            center: center
        )
        let blockAllPrefs = applier.buildCefShieldsPreferences()
        #expect(blockAllPrefs.cookieControlsMode == 1)
        #expect(blockAllPrefs.defaultCookiesSetting == 2)
        #expect(blockAllPrefs.defaultJavascriptSetting == 2)

        let prefDict = applier.buildCefShieldsPreferencesStruct().asPreferenceDictionary
        #expect(prefDict[CefShieldsPreferences.cookieControlsModePrefKey] == 1)
        #expect(prefDict[CefShieldsPreferences.defaultCookiesSettingPrefKey] == 2)
        #expect(prefDict[CefShieldsPreferences.defaultJavascriptSettingPrefKey] == 2)
    }

    // MARK: - Three-Tier Fingerprinting Protection Script

    @Test("Generates empty, standard, and strict anti-fingerprinting scripts with scheme guards and deterministic seed")
    func generatesThreeTierFingerprintingProtectionScripts() {
        let applierA = makeIsolatedApplier(sessionSeed: 0xABCD_1234_0000_0001)
        let applierB = makeIsolatedApplier(sessionSeed: 0xABCD_1234_0000_0001)
        let applierOther = makeIsolatedApplier(sessionSeed: 0x9999_8888_7777_6666)

        // 1. Disabled returns empty string.
        #expect(applierA.buildFingerprintingProtectionScript(level: .disabled).isEmpty)

        // 2. Standard covers Canvas toDataURL, getImageData, hardwareConcurrency, deviceMemory,
        //    and guards chrome-extension: / prism: without injecting WebGL/Audio strict patches.
        let standardScript = applierA.buildFingerprintingProtectionScript(level: .standard)
        #expect(!standardScript.isEmpty)
        #expect(standardScript.contains("chrome-extension:"))
        #expect(standardScript.contains("prism:"))
        #expect(standardScript.contains("HTMLCanvasElement.prototype.toDataURL"))
        #expect(standardScript.contains("CanvasRenderingContext2D.prototype.getImageData"))
        #expect(standardScript.contains("hardwareConcurrency"))
        #expect(standardScript.contains("deviceMemory"))
        #expect(!standardScript.contains("WebGLRenderingContext"))
        #expect(!standardScript.contains("AudioBuffer.prototype.getChannelData"))

        // Deterministic for identical sessionSeed; distinct for a different sessionSeed.
        #expect(standardScript == applierB.buildFingerprintingProtectionScript(level: .standard))
        #expect(standardScript != applierOther.buildFingerprintingProtectionScript(level: .standard))

        // 3. Strict includes all Standard protections plus WebGL getParameter and AudioBuffer getChannelData.
        let strictScript = applierA.buildFingerprintingProtectionScript(level: .strict)
        #expect(strictScript.contains("chrome-extension:"))
        #expect(strictScript.contains("prism:"))
        #expect(strictScript.contains("HTMLCanvasElement.prototype.toDataURL"))
        #expect(strictScript.contains("CanvasRenderingContext2D.prototype.getImageData"))
        #expect(strictScript.contains("hardwareConcurrency"))
        #expect(strictScript.contains("deviceMemory"))
        #expect(strictScript.contains("WebGLRenderingContext"))
        #expect(strictScript.contains("getParameter"))
        #expect(strictScript.contains("AudioBuffer.prototype.getChannelData"))
    }

    // MARK: - Cross-Site Social Tracker Blocking

    @Test("Blocks cross-site social embeds when enabled while allowing first-party, non-social, and disabled states")
    func blocksCrossSiteSocialTrackersAccurately() {
        let center = NotificationCenter()
        let applier = makeIsolatedApplier(center: center)
        let newsSite = "https://news.example.com/world/story"

        // Cross-site social embed scripts are blocked when enabled (default: true).
        #expect(applier.shouldBlockSocialTracker(
            requestURL: "https://connect.facebook.net/en_US/sdk.js",
            sourceURL: newsSite
        ) == true)
        #expect(applier.shouldBlockSocialTracker(
            requestURL: "https://platform.twitter.com/widgets.js",
            sourceURL: newsSite
        ) == true)
        #expect(applier.shouldBlockSocialTracker(
            requestURL: "https://platform.x.com/widgets.js",
            sourceURL: newsSite
        ) == true)
        #expect(applier.shouldBlockSocialTracker(
            requestURL: "https://platform.linkedin.com/in.js",
            sourceURL: newsSite
        ) == true)
        #expect(applier.shouldBlockSocialTracker(
            requestURL: "https://widgets.pinterest.com/v1/urls/count.json",
            sourceURL: newsSite
        ) == true)

        // First-party requests on the social network's own site are allowed.
        #expect(applier.shouldBlockSocialTracker(
            requestURL: "https://connect.facebook.net/en_US/sdk.js",
            sourceURL: "https://www.facebook.com/profile"
        ) == false)
        #expect(applier.shouldBlockSocialTracker(
            requestURL: "https://platform.twitter.com/widgets.js",
            sourceURL: "https://x.com/home"
        ) == false)
        #expect(applier.shouldBlockSocialTracker(
            requestURL: "https://platform.linkedin.com/in.js",
            sourceURL: "https://www.linkedin.com/feed/"
        ) == false)

        // Ordinary third-party CDN scripts and internal/extension sources are never blocked.
        #expect(applier.shouldBlockSocialTracker(
            requestURL: "https://cdn.jsdelivr.net/npm/app.js",
            sourceURL: newsSite
        ) == false)
        #expect(applier.shouldBlockSocialTracker(
            requestURL: "https://connect.facebook.net/en_US/sdk.js",
            sourceURL: "chrome-extension://abcdefghijklmnop/panel.html"
        ) == false)
        #expect(applier.shouldBlockSocialTracker(
            requestURL: "https://connect.facebook.net/en_US/sdk.js",
            sourceURL: "prism://newtab"
        ) == false)

        // Turning off blockSocialEmbeds allows all social widgets immediately.
        BrowserPreferencesBroadcast.postShieldsPreferencesChanged(
            httpsUpgradeLevel: .standard,
            fingerprintingBlockingLevel: .standard,
            cookieBlockingLevel: "僅封鎖跨網站",
            blockScriptsByDefault: false,
            blockSocialEmbeds: false,
            center: center
        )
        #expect(applier.shouldBlockSocialTracker(
            requestURL: "https://connect.facebook.net/en_US/sdk.js",
            sourceURL: newsSite
        ) == false)
        #expect(applier.shouldBlockSocialTracker(
            requestURL: "https://platform.twitter.com/widgets.js",
            sourceURL: newsSite
        ) == false)
    }

    // MARK: - Live Broadcast Reactivity & RAII Zero-Leak Cleanup

    @Test("Notification broadcasts trigger live callbacks immediately and observer box tears down on deinit")
    func broadcastsTriggerCallbacksAndCleanupOnDeinit() {
        let center = NotificationCenter()

        var observedShieldLevels: [ShieldMode] = []
        var observedCefPrefs: [CefShieldsPreferences] = []
        var observedScripts: [String] = []
        var observedSnapshots: [ShieldsPolicySnapshot] = []

        do {
            let applier = makeIsolatedApplier(center: center, sessionSeed: 777)
            applier.onDefaultShieldLevelChanged = { observedShieldLevels.append($0) }
            applier.onCefPreferencesChanged = { observedCefPrefs.append($0) }
            applier.onFingerprintingScriptChanged = { observedScripts.append($0) }
            applier.onPolicyChanged = { observedSnapshots.append($0) }

            BraveAppearanceBroadcast.postDefaultShieldLevelChanged(.aggressive, center: center)
            #expect(applier.defaultShieldLevel == .aggressive)
            #expect(observedShieldLevels == [.aggressive])
            #expect(observedSnapshots.count == 1)
            #expect(observedSnapshots.last?.defaultShieldLevel == .aggressive)

            BrowserPreferencesBroadcast.postShieldsPreferencesChanged(
                httpsUpgradeLevel: .strict,
                fingerprintingBlockingLevel: .strict,
                cookieBlockingLevel: "封鎖全部",
                blockScriptsByDefault: true,
                blockSocialEmbeds: false,
                center: center
            )

            #expect(applier.httpsUpgradeLevel == .strict)
            #expect(applier.fingerprintingBlockingLevel == .strict)
            #expect(applier.cookieBlockingPolicy == .blockAll)
            #expect(applier.blockScriptsByDefault == true)
            #expect(applier.blockSocialEmbeds == false)

            #expect(observedCefPrefs == [
                CefShieldsPreferences(
                    cookieControlsMode: 1,
                    defaultCookiesSetting: 2,
                    defaultJavascriptSetting: 2
                ),
            ])
            #expect(observedScripts.count == 1)
            #expect(observedScripts[0].contains("WebGLRenderingContext"))
            #expect(observedSnapshots.count == 2)
        }

        // After `applier` is deallocated, RAII observer box must have removed all observers.
        let levelCountBefore = observedShieldLevels.count
        let prefsCountBefore = observedCefPrefs.count
        let snapshotCountBefore = observedSnapshots.count

        BraveAppearanceBroadcast.postDefaultShieldLevelChanged(.paused, center: center)
        BrowserPreferencesBroadcast.postShieldsPreferencesChanged(
            httpsUpgradeLevel: .disabled,
            fingerprintingBlockingLevel: .disabled,
            cookieBlockingLevel: "允許全部",
            blockScriptsByDefault: false,
            blockSocialEmbeds: true,
            center: center
        )

        #expect(observedShieldLevels.count == levelCountBefore)
        #expect(observedCefPrefs.count == prefsCountBefore)
        #expect(observedSnapshots.count == snapshotCountBefore)
    }
}
