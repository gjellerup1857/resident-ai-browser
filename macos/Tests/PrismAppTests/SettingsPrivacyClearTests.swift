import Foundation
import PrismAppCore
import Testing

@Suite("Privacy & Clear Browsing Data Applier Tests")
@MainActor
struct SettingsPrivacyClearTests {
    // MARK: - Safe Browsing Mapping

    @Test("Safe Browsing levels map accurately to safebrowsing.enabled and safebrowsing.enhanced")
    func safeBrowsingLevelMappings() {
        let center = NotificationCenter()
        let store = BrowserPreferencesStore(userDefaults: nil)

        let noneApplier = PrivacyAndClearDataApplier(
            preferencesStore: store,
            notificationCenter: center,
            safeBrowsingLevel: SafeBrowsingLevel.none
        )
        let noneBatch = noneApplier.buildCefPrivacyPreferences()
        #expect(noneBatch.safeBrowsingEnabled == false)
        #expect(noneBatch.safeBrowsingEnhanced == false)
        #expect(noneBatch.boolPreferences[CefPrivacyPreferenceBatch.PreferenceKey.safeBrowsingEnabled] == false)
        #expect(noneBatch.boolPreferences[CefPrivacyPreferenceBatch.PreferenceKey.safeBrowsingEnhanced] == false)

        let standardApplier = PrivacyAndClearDataApplier(
            preferencesStore: store,
            notificationCenter: center,
            safeBrowsingLevel: .standard
        )
        let standardBatch = standardApplier.buildCefPrivacyPreferences()
        #expect(standardBatch.safeBrowsingEnabled == true)
        #expect(standardBatch.safeBrowsingEnhanced == false)
        #expect(standardBatch.boolPreferences[CefPrivacyPreferenceBatch.PreferenceKey.safeBrowsingEnabled] == true)
        #expect(standardBatch.boolPreferences[CefPrivacyPreferenceBatch.PreferenceKey.safeBrowsingEnhanced] == false)

        let enhancedApplier = PrivacyAndClearDataApplier(
            preferencesStore: store,
            notificationCenter: center,
            safeBrowsingLevel: .enhanced
        )
        let enhancedBatch = enhancedApplier.buildCefPrivacyPreferences()
        #expect(enhancedBatch.safeBrowsingEnabled == true)
        #expect(enhancedBatch.safeBrowsingEnhanced == true)
        #expect(enhancedBatch.boolPreferences[CefPrivacyPreferenceBatch.PreferenceKey.safeBrowsingEnabled] == true)
        #expect(enhancedBatch.boolPreferences[CefPrivacyPreferenceBatch.PreferenceKey.safeBrowsingEnhanced] == true)
    }

    // MARK: - DNS over HTTPS Provider & Mode Mapping

    @Test("All DNS over HTTPS providers and off/automatic/secure modes map to canonical Chromium prefs")
    func dnsOverHttpsProviderMappings() {
        let center = NotificationCenter()
        let store = BrowserPreferencesStore(userDefaults: nil)
        let applier = PrivacyAndClearDataApplier(
            preferencesStore: store,
            notificationCenter: center
        )

        let expectedMappings: [(DnsOverHttpsProvider, String, String)] = [
            (.osDefault, "automatic", ""),
            (.cloudflare, "secure", "https://cloudflare-dns.com/dns-query"),
            (.google, "secure", "https://dns.google/dns-query"),
            (.quad9, "secure", "https://dns.quad9.net/dns-query"),
            (.nextDns, "secure", "https://dns.nextdns.io/dns-query"),
        ]

        for (provider, expectedMode, expectedTemplate) in expectedMappings {
            let batch = applier.updatePreferences(
                dnsOverHttpsProvider: provider,
                dnsOverHttpsEnabled: true
            )
            #expect(batch.dnsOverHttpsMode == expectedMode)
            #expect(batch.dnsOverHttpsTemplates == expectedTemplate)
            #expect(batch.stringPreferences[CefPrivacyPreferenceBatch.PreferenceKey.dnsOverHttpsMode] == expectedMode)
            #expect(batch.stringPreferences[CefPrivacyPreferenceBatch.PreferenceKey.dnsOverHttpsTemplates] == expectedTemplate)
        }

        // Explicitly disabling DoH must force mode = "off" and empty templates even with a selected provider.
        let offBatch = applier.updatePreferences(
            dnsOverHttpsProvider: .cloudflare,
            dnsOverHttpsEnabled: false
        )
        #expect(offBatch.dnsOverHttpsMode == "off")
        #expect(offBatch.dnsOverHttpsTemplates == "")
        #expect(offBatch.stringPreferences[CefPrivacyPreferenceBatch.PreferenceKey.dnsOverHttpsMode] == "off")
        #expect(offBatch.stringPreferences[CefPrivacyPreferenceBatch.PreferenceKey.dnsOverHttpsTemplates] == "")
    }

    // MARK: - DNT, Third-Party Cookies & Global Privacy Control

    @Test("DNT, Third-Party Cookies, and Global Privacy Control script map accurately")
    func dntCookiesAndGlobalPrivacyControl() {
        let center = NotificationCenter()
        let store = BrowserPreferencesStore(userDefaults: nil)
        let applier = PrivacyAndClearDataApplier(
            preferencesStore: store,
            notificationCenter: center,
            sendDoNotTrack: true,
            globalPrivacyControl: true,
            blockThirdPartyCookies: true
        )

        let enabledBatch = applier.buildCefPrivacyPreferences()
        #expect(enabledBatch.enableDoNotTrack == true)
        #expect(enabledBatch.blockThirdPartyCookies == true)
        #expect(enabledBatch.globalPrivacyControlEnabled == true)
        #expect(enabledBatch.boolPreferences[CefPrivacyPreferenceBatch.PreferenceKey.enableDoNotTrack] == true)
        #expect(enabledBatch.boolPreferences[CefPrivacyPreferenceBatch.PreferenceKey.blockThirdPartyCookies] == true)

        let enabledScript = applier.buildGlobalPrivacyControlScript(enabled: true)
        #expect(!enabledScript.isEmpty)
        #expect(enabledScript.contains("globalPrivacyControl"))
        #expect(enabledScript.contains("Object.defineProperty"))
        #expect(enabledScript.contains("Navigator.prototype"))
        #expect(enabledScript.contains("return true") || enabledScript.contains("() => true"))
        #expect(enabledScript.contains("configurable: true"))

        let disabledScript = applier.buildGlobalPrivacyControlScript(enabled: false)
        #expect(disabledScript.isEmpty)

        let relaxedBatch = applier.updatePreferences(
            sendDoNotTrack: false,
            globalPrivacyControl: false,
            blockThirdPartyCookies: false
        )
        #expect(relaxedBatch.enableDoNotTrack == false)
        #expect(relaxedBatch.blockThirdPartyCookies == false)
        #expect(relaxedBatch.globalPrivacyControlEnabled == false)
        #expect(applier.buildGlobalPrivacyControlScript().isEmpty)
    }

    // MARK: - Notification Listening & RAII Zero-Leak Teardown

    @Test("Privacy and Shields notifications update CEF prefs immediately and deinit removes observers with zero leaks")
    func privacyNotificationsAndRaiiTeardown() {
        let center = NotificationCenter()
        let store = BrowserPreferencesStore(userDefaults: nil)

        var receivedBatches: [CefPrivacyPreferenceBatch] = []
        var receivedScripts: [String] = []

        var applier: PrivacyAndClearDataApplier? = PrivacyAndClearDataApplier(
            preferencesStore: store,
            notificationCenter: center,
            onApplyCefPrivacyPreferences: { batch in
                receivedBatches.append(batch)
            },
            onApplyGlobalPrivacyControlScript: { script in
                receivedScripts.append(script)
            }
        )

        BrowserPreferencesBroadcast.postPrivacyPreferencesChanged(
            safeBrowsingLevel: .enhanced,
            dnsOverHttpsProvider: .quad9,
            sendDoNotTrackHeader: false,
            center: center
        )

        #expect(receivedBatches.count == 1)
        #expect(receivedScripts.count == 1)
        #expect(receivedBatches.last?.safeBrowsingEnabled == true)
        #expect(receivedBatches.last?.safeBrowsingEnhanced == true)
        #expect(receivedBatches.last?.dnsOverHttpsMode == "secure")
        #expect(receivedBatches.last?.dnsOverHttpsTemplates == "https://dns.quad9.net/dns-query")
        #expect(receivedBatches.last?.enableDoNotTrack == false)
        #expect(applier?.lastAppliedBatch == receivedBatches.last)

        // Shields cookie blocking broadcast must synchronize profile.block_third_party_cookies.
        BrowserPreferencesBroadcast.postShieldsPreferencesChanged(
            httpsUpgradeLevel: .standard,
            fingerprintingBlockingLevel: .standard,
            cookieBlockingLevel: "允許全部",
            blockScriptsByDefault: false,
            blockSocialEmbeds: true,
            center: center
        )
        #expect(receivedBatches.count == 2)
        #expect(receivedBatches.last?.blockThirdPartyCookies == false)

        // Extended notification userInfo updates GPC & DoH enabled flag directly.
        center.post(
            name: BrowserPreferencesBroadcast.didChangePrivacyPreferencesNotification,
            object: nil,
            userInfo: [
                PrivacyAndClearDataApplier.NotificationKeys.globalPrivacyControl: false,
                PrivacyAndClearDataApplier.NotificationKeys.dnsOverHttpsEnabled: false,
                PrivacyAndClearDataApplier.NotificationKeys.blockThirdPartyCookies: true,
            ]
        )
        #expect(receivedBatches.count == 3)
        #expect(receivedBatches.last?.dnsOverHttpsMode == "off")
        #expect(receivedBatches.last?.blockThirdPartyCookies == true)
        #expect(receivedScripts.last == "")

        // Releasing applier must remove all observers via RAII box so subsequent posts fire zero callbacks.
        weak let weakApplier = applier
        applier = nil
        #expect(weakApplier == nil)

        BrowserPreferencesBroadcast.postPrivacyPreferencesChanged(
            safeBrowsingLevel: .none,
            dnsOverHttpsProvider: .google,
            sendDoNotTrackHeader: true,
            center: center
        )
        #expect(receivedBatches.count == 3)
        #expect(receivedScripts.count == 3)
    }

    // MARK: - Clear Browsing Data Time Range Calculation & Execution

    @Test("Time range cutoff computation handles 1h, 24h, 7d, 4w, all-time, and non-positive clamping")
    func clearBrowsingDataCutoffComputation() throws {
        let fixedNow = Date(timeIntervalSince1970: 1_750_000_000)

        #expect(PrivacyAndClearDataApplier.computeCutoffDate(timeRangeHours: nil, now: fixedNow) == nil)

        let presets: [Int] = [1, 24, 168, 672]
        for hours in presets {
            let cutoff = try #require(
                PrivacyAndClearDataApplier.computeCutoffDate(timeRangeHours: hours, now: fixedNow)
            )
            let expected = fixedNow.addingTimeInterval(-TimeInterval(hours) * 3600)
            #expect(cutoff == expected)
        }

        // Non-positive hour inputs clamp safely to 1 hour.
        let clampedZero = try #require(
            PrivacyAndClearDataApplier.computeCutoffDate(timeRangeHours: 0, now: fixedNow)
        )
        let clampedNegative = try #require(
            PrivacyAndClearDataApplier.computeCutoffDate(timeRangeHours: -12, now: fixedNow)
        )
        let oneHourAgo = fixedNow.addingTimeInterval(-3600)
        #expect(clampedZero == oneHourAgo)
        #expect(clampedNegative == oneHourAgo)
    }

    @Test("executeClearBrowsingData invokes only selected closures with exact cutoffDate and returns factual stats")
    func executeClearBrowsingDataSelectiveAndAllTime() {
        let center = NotificationCenter()
        let store = BrowserPreferencesStore(userDefaults: nil)
        let fixedNow = Date(timeIntervalSince1970: 1_760_000_000)

        var historyCalls: [Date?] = []
        var cookieCacheCalls: [(Date?, Bool, Bool)] = []
        var downloadCalls: [Date?] = []
        var completedReports: [ClearBrowsingDataReport] = []

        let applier = PrivacyAndClearDataApplier(
            preferencesStore: store,
            notificationCenter: center,
            onClearHistorySince: { cutoff in
                historyCalls.append(cutoff)
                return 42
            },
            onClearCookiesAndCacheSince: { cutoff, clearCookies, clearCache in
                cookieCacheCalls.append((cutoff, clearCookies, clearCache))
                // Intentionally return (true, true) to verify applier masks by requested options.
                return (true, true)
            },
            onClearDownloadsSince: { cutoff in
                downloadCalls.append(cutoff)
                return 7
            },
            onDidCompleteClearBrowsingData: { report in
                completedReports.append(report)
            }
        )

        // 1. All categories over past 24 hours.
        let options24h = ClearBrowsingDataOptions(
            clearHistory: true,
            clearCookies: true,
            clearCache: true,
            clearDownloadHistory: true,
            timeRangeHours: 24
        )
        let report24h = applier.executeClearBrowsingData(options24h, now: fixedNow)
        let expectedCutoff24h = fixedNow.addingTimeInterval(-24 * 3600)

        #expect(report24h.cutoffDate == expectedCutoff24h)
        #expect(report24h.clearedHistoryCount == 42)
        #expect(report24h.clearedCookies == true)
        #expect(report24h.clearedCache == true)
        #expect(report24h.clearedDownloadsCount == 7)
        #expect(report24h.didExecuteAnyAction == true)
        #expect(report24h.isExitCleanup == false)
        #expect(report24h.outcome == ClearBrowsingDataOutcome(
            clearedHistoryCount: 42,
            clearedCookies: true,
            clearedCache: true,
            clearedDownloadHistory: true
        ))
        #expect(historyCalls == [expectedCutoff24h])
        #expect(cookieCacheCalls.count == 1)
        #expect(cookieCacheCalls[0].0 == expectedCutoff24h)
        #expect(cookieCacheCalls[0].1 == true)
        #expect(cookieCacheCalls[0].2 == true)
        #expect(downloadCalls == [expectedCutoff24h])

        // 2. Cookies-only all time (nil cutoff): history & downloads must NOT be invoked, cache must report false.
        let cookiesOnlyAllTime = ClearBrowsingDataOptions(
            clearHistory: false,
            clearCookies: true,
            clearCache: false,
            clearDownloadHistory: false,
            timeRangeHours: nil
        )
        let reportCookiesOnly = applier.executeClearBrowsingData(cookiesOnlyAllTime, now: fixedNow)
        #expect(reportCookiesOnly.cutoffDate == nil)
        #expect(reportCookiesOnly.clearedHistoryCount == 0)
        #expect(reportCookiesOnly.clearedCookies == true)
        #expect(reportCookiesOnly.clearedCache == false)
        #expect(reportCookiesOnly.clearedDownloadsCount == 0)
        #expect(reportCookiesOnly.didExecuteAnyAction == true)
        #expect(historyCalls.count == 1)
        #expect(cookieCacheCalls.count == 2)
        #expect(cookieCacheCalls[1].0 == nil)
        #expect(cookieCacheCalls[1].1 == true)
        #expect(cookieCacheCalls[1].2 == false)
        #expect(downloadCalls.count == 1)

        // 3. Empty selection: zero closures invoked, didExecuteAnyAction == false.
        let emptySelection = ClearBrowsingDataOptions(
            clearHistory: false,
            clearCookies: false,
            clearCache: false,
            clearDownloadHistory: false,
            timeRangeHours: 1
        )
        let emptyReport = applier.executeClearBrowsingData(emptySelection, now: fixedNow)
        #expect(emptyReport.didExecuteAnyAction == false)
        #expect(emptyReport.clearedHistoryCount == 0)
        #expect(emptyReport.clearedCookies == false)
        #expect(emptyReport.clearedCache == false)
        #expect(emptyReport.clearedDownloadsCount == 0)
        #expect(historyCalls.count == 1)
        #expect(cookieCacheCalls.count == 2)
        #expect(downloadCalls.count == 1)
        #expect(completedReports.count == 3)
    }

    @Test("didRequestClearBrowsingDataNotification triggers real cleanup and ignores malformed empty notifications")
    func clearBrowsingDataNotificationTrigger() {
        let center = NotificationCenter()
        let store = BrowserPreferencesStore(userDefaults: nil)
        var historyInvocationCount = 0
        var downloadInvocationCount = 0

        let applier = PrivacyAndClearDataApplier(
            preferencesStore: store,
            notificationCenter: center,
            onClearHistorySince: { _ in
                historyInvocationCount += 1
                return 9
            },
            onClearDownloadsSince: { _ in
                downloadInvocationCount += 1
                return 3
            }
        )

        // Malformed empty notification must be ignored safely.
        center.post(
            name: BrowserPreferencesBroadcast.didRequestClearBrowsingDataNotification,
            object: nil,
            userInfo: nil
        )
        #expect(historyInvocationCount == 0)
        #expect(downloadInvocationCount == 0)
        #expect(applier.lastClearReport == nil)

        // Standard broadcast must trigger cleanup with parsed options.
        let requested = ClearBrowsingDataOptions(
            clearHistory: true,
            clearCookies: false,
            clearCache: false,
            clearDownloadHistory: true,
            timeRangeHours: 168
        )
        BrowserPreferencesBroadcast.postClearBrowsingDataRequested(requested, center: center)

        #expect(historyInvocationCount == 1)
        #expect(downloadInvocationCount == 1)
        #expect(applier.lastClearReport?.options == requested)
        #expect(applier.lastClearReport?.clearedHistoryCount == 9)
        #expect(applier.lastClearReport?.clearedDownloadsCount == 3)
        #expect(applier.lastClearReport?.cutoffDate != nil)
    }

    // MARK: - Exit Cleanup Guard & UserDefaults Persistence

    @Test("performExitCleanupIfConfigured respects clearBrowsingDataOnExit guard and persists settings cleanly")
    func exitCleanupGuardAndPersistence() throws {
        let suiteName = "com.projectprism.tests.privacy.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let center = NotificationCenter()
        let store = BrowserPreferencesStore(userDefaults: defaults)
        let fixedNow = Date(timeIntervalSince1970: 1_770_000_000)

        var historyCleared = 0
        var cookiesCleared = 0
        var downloadsCleared = 0

        let applier = PrivacyAndClearDataApplier(
            preferencesStore: store,
            notificationCenter: center,
            onClearHistorySince: { _ in
                historyCleared += 1
                return 15
            },
            onClearCookiesAndCacheSince: { _, clearCookies, clearCache in
                cookiesCleared += 1
                return (clearCookies, clearCache)
            },
            onClearDownloadsSince: { _ in
                downloadsCleared += 1
                return 4
            }
        )

        // Safe default: clearBrowsingDataOnExit is false -> exit cleanup must be a no-op.
        #expect(applier.clearBrowsingDataOnExit == false)
        #expect(applier.performExitCleanupIfConfigured(now: fixedNow) == nil)
        #expect(applier.exitCleanupExecutionCount == 0)
        #expect(historyCleared == 0)
        #expect(cookiesCleared == 0)
        #expect(downloadsCleared == 0)

        // Enabling exit cleanup with zero selected categories must still guard against no-op runs.
        applier.updatePreferences(
            clearBrowsingDataOnExit: true,
            exitCleanupOptions: ClearBrowsingDataOptions(
                clearHistory: false,
                clearCookies: false,
                clearCache: false,
                clearDownloadHistory: false,
                timeRangeHours: nil
            )
        )
        #expect(applier.performExitCleanupIfConfigured(now: fixedNow) == nil)
        #expect(applier.exitCleanupExecutionCount == 0)

        // Configure realistic exit cleanup options and verify execution + persistence across instances.
        let configuredExitOptions = ClearBrowsingDataOptions(
            clearHistory: true,
            clearCookies: true,
            clearCache: true,
            clearDownloadHistory: true,
            timeRangeHours: nil
        )
        applier.updatePreferences(
            safeBrowsingLevel: .enhanced,
            dnsOverHttpsProvider: .nextDns,
            dnsOverHttpsEnabled: true,
            sendDoNotTrack: true,
            globalPrivacyControl: true,
            blockThirdPartyCookies: true,
            clearBrowsingDataOnExit: true,
            exitCleanupOptions: configuredExitOptions
        )

        let exitReport = try #require(applier.performExitCleanupIfConfigured(now: fixedNow))
        #expect(exitReport.isExitCleanup == true)
        #expect(exitReport.cutoffDate == nil)
        #expect(exitReport.clearedHistoryCount == 15)
        #expect(exitReport.clearedCookies == true)
        #expect(exitReport.clearedCache == true)
        #expect(exitReport.clearedDownloadsCount == 4)
        #expect(exitReport.didExecuteAnyAction == true)
        #expect(applier.exitCleanupExecutionCount == 1)

        // A freshly initialized applier sharing the same UserDefaults must restore all persisted preferences.
        let reloaded = PrivacyAndClearDataApplier(
            preferencesStore: store,
            notificationCenter: NotificationCenter()
        )
        #expect(reloaded.safeBrowsingLevel == .enhanced)
        #expect(reloaded.dnsOverHttpsProvider == .nextDns)
        #expect(reloaded.dnsOverHttpsEnabled == true)
        #expect(reloaded.sendDoNotTrack == true)
        #expect(reloaded.globalPrivacyControl == true)
        #expect(reloaded.blockThirdPartyCookies == true)
        #expect(reloaded.clearBrowsingDataOnExit == true)
        #expect(reloaded.exitCleanupOptions == configuredExitOptions)

        let reloadedBatch = reloaded.buildCefPrivacyPreferences()
        #expect(reloadedBatch.safeBrowsingEnabled == true)
        #expect(reloadedBatch.safeBrowsingEnhanced == true)
        #expect(reloadedBatch.dnsOverHttpsMode == "secure")
        #expect(reloadedBatch.dnsOverHttpsTemplates == "https://dns.nextdns.io/dns-query")
    }
}
