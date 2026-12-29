import Foundation

// MARK: - CEF Privacy Preference Models

/// Chromium / CEF `dns_over_https.mode` wire values.
public enum CefDnsOverHttpsMode: String, CaseIterable, Sendable, Equatable, Codable, Hashable {
    case off = "off"
    case automatic = "automatic"
    case secure = "secure"
}

/// Immutable, `Sendable` snapshot of Chromium/CEF privacy preferences derived from
/// Project Prism's Privacy & Security settings.
public struct CefPrivacyPreferenceBatch: Sendable, Equatable, Codable {
    /// Canonical Chromium / CEF preference keys.
    public enum PreferenceKey {
        public static let safeBrowsingEnabled = "safebrowsing.enabled"
        public static let safeBrowsingEnhanced = "safebrowsing.enhanced"
        public static let dnsOverHttpsMode = "dns_over_https.mode"
        public static let dnsOverHttpsTemplates = "dns_over_https.templates"
        public static let enableDoNotTrack = "enable_do_not_track"
        public static let blockThirdPartyCookies = "profile.block_third_party_cookies"
    }

    /// Maps to Chromium `safebrowsing.enabled`.
    public let safeBrowsingEnabled: Bool
    /// Maps to Chromium `safebrowsing.enhanced`.
    public let safeBrowsingEnhanced: Bool
    /// Maps to Chromium `dns_over_https.mode` (`"automatic"`, `"secure"`, or `"off"`).
    public let dnsOverHttpsMode: String
    /// Maps to Chromium `dns_over_https.templates` (empty string when mode is `"automatic"` or `"off"`).
    public let dnsOverHttpsTemplates: String
    /// Maps to Chromium `enable_do_not_track`.
    public let enableDoNotTrack: Bool
    /// Maps to Chromium `profile.block_third_party_cookies`.
    public let blockThirdPartyCookies: Bool
    /// Reflects whether Global Privacy Control (`navigator.globalPrivacyControl = true`) is active.
    public let globalPrivacyControlEnabled: Bool

    public init(
        safeBrowsingEnabled: Bool,
        safeBrowsingEnhanced: Bool,
        dnsOverHttpsMode: String,
        dnsOverHttpsTemplates: String,
        enableDoNotTrack: Bool,
        blockThirdPartyCookies: Bool,
        globalPrivacyControlEnabled: Bool = true
    ) {
        self.safeBrowsingEnabled = safeBrowsingEnabled
        self.safeBrowsingEnhanced = safeBrowsingEnhanced
        self.dnsOverHttpsMode = dnsOverHttpsMode
        self.dnsOverHttpsTemplates = dnsOverHttpsTemplates
        self.enableDoNotTrack = enableDoNotTrack
        self.blockThirdPartyCookies = blockThirdPartyCookies
        self.globalPrivacyControlEnabled = globalPrivacyControlEnabled
    }

    /// Boolean Chromium preferences keyed by canonical CEF preference path.
    public var boolPreferences: [String: Bool] {
        [
            PreferenceKey.safeBrowsingEnabled: safeBrowsingEnabled,
            PreferenceKey.safeBrowsingEnhanced: safeBrowsingEnhanced,
            PreferenceKey.enableDoNotTrack: enableDoNotTrack,
            PreferenceKey.blockThirdPartyCookies: blockThirdPartyCookies,
        ]
    }

    /// String Chromium preferences keyed by canonical CEF preference path.
    public var stringPreferences: [String: String] {
        [
            PreferenceKey.dnsOverHttpsMode: dnsOverHttpsMode,
            PreferenceKey.dnsOverHttpsTemplates: dnsOverHttpsTemplates,
        ]
    }
}

// MARK: - Clear Browsing Data Report

/// Detailed, factual execution report returned after clearing browsing data.
public struct ClearBrowsingDataReport: Sendable, Equatable {
    public let options: ClearBrowsingDataOptions
    public let executedAt: Date
    public let cutoffDate: Date?
    public let clearedHistoryCount: Int
    public let clearedCookies: Bool
    public let clearedCache: Bool
    public let clearedDownloadsCount: Int
    public let didExecuteAnyAction: Bool
    public let isExitCleanup: Bool

    public init(
        options: ClearBrowsingDataOptions,
        executedAt: Date,
        cutoffDate: Date?,
        clearedHistoryCount: Int,
        clearedCookies: Bool,
        clearedCache: Bool,
        clearedDownloadsCount: Int,
        didExecuteAnyAction: Bool,
        isExitCleanup: Bool = false
    ) {
        self.options = options
        self.executedAt = executedAt
        self.cutoffDate = cutoffDate
        self.clearedHistoryCount = clearedHistoryCount
        self.clearedCookies = clearedCookies
        self.clearedCache = clearedCache
        self.clearedDownloadsCount = clearedDownloadsCount
        self.didExecuteAnyAction = didExecuteAnyAction
        self.isExitCleanup = isExitCleanup
    }

    /// Projects this detailed report into the legacy `ClearBrowsingDataOutcome` contract.
    public var outcome: ClearBrowsingDataOutcome {
        ClearBrowsingDataOutcome(
            clearedHistoryCount: clearedHistoryCount,
            clearedCookies: clearedCookies,
            clearedCache: clearedCache,
            clearedDownloadHistory: options.clearDownloadHistory && clearedDownloadsCount > 0
        )
    }
}

// MARK: - RAII Notification Observer Box

/// Non-isolated RAII token holder guaranteeing zero `NotificationCenter` observer leaks on deinit.
private final class PrivacyApplierObserverBox: @unchecked Sendable {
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

// MARK: - Sendable Notification Payloads

private struct PrivacyNotificationPayload: Sendable {
    let safeBrowsingLevel: SafeBrowsingLevel?
    let dnsOverHttpsProvider: DnsOverHttpsProvider?
    let dnsOverHttpsEnabled: Bool?
    let sendDoNotTrack: Bool?
    let globalPrivacyControl: Bool?
    let blockThirdPartyCookies: Bool?
    let clearBrowsingDataOnExit: Bool?
}

private struct ClearBrowsingDataNotificationPayload: Sendable {
    let options: ClearBrowsingDataOptions
}

private struct ShieldsCookieNotificationPayload: Sendable {
    let cookieBlockingLevel: String
}

private struct PersistedExitCleanupOptions: Codable, Sendable, Equatable {
    let clearHistory: Bool
    let clearCookies: Bool
    let clearCache: Bool
    let clearDownloadHistory: Bool
    let timeRangeHours: Int?

    init(options: ClearBrowsingDataOptions) {
        self.clearHistory = options.clearHistory
        self.clearCookies = options.clearCookies
        self.clearCache = options.clearCache
        self.clearDownloadHistory = options.clearDownloadHistory
        self.timeRangeHours = options.timeRangeHours
    }

    var asClearOptions: ClearBrowsingDataOptions {
        ClearBrowsingDataOptions(
            clearHistory: clearHistory,
            clearCookies: clearCookies,
            clearCache: clearCache,
            clearDownloadHistory: clearDownloadHistory,
            timeRangeHours: timeRangeHours
        )
    }
}

// MARK: - Privacy & Clear Browsing Data Applier

/// Settings engine applier responsible for:
/// 1. Observing `BrowserPreferencesBroadcast.didChangePrivacyPreferencesNotification`
///    and `BrowserPreferencesBroadcast.didRequestClearBrowsingDataNotification` via an RAII observer box.
/// 2. Translating Safe Browsing, DNS over HTTPS, Do Not Track, and Third-Party Cookie preferences
///    into Chromium / CEF preference batches.
/// 3. Generating the Global Privacy Control (`navigator.globalPrivacyControl = true`) injection script.
/// 4. Executing time-ranged local & CEF browsing data cleanup and exit-time automatic cleanup.
@MainActor
public final class PrivacyAndClearDataApplier {
    /// Additional `UserDefaults` keys owned by the privacy applier layer.
    public enum Keys {
        public static let globalPrivacyControl = "com.projectprism.browser.globalPrivacyControl"
        public static let blockThirdPartyCookies = "com.projectprism.browser.blockThirdPartyCookies"
        public static let clearBrowsingDataOnExit = "com.projectprism.browser.clearBrowsingDataOnExit"
        public static let clearOnExitOptions = "com.projectprism.browser.clearOnExitOptions"
        public static let dnsOverHttpsEnabled = "com.projectprism.browser.dnsOverHttpsEnabled"
        /// Mirrors `SettingsViewModel`'s cookie blocking defaults key for fallback derivation.
        public static let legacyCookieBlockingLevel = "com.projectprism.browser.cookieBlockingLevel"
    }

    /// Extended `userInfo` keys recognized in privacy preference notifications.
    public enum NotificationKeys {
        public static let globalPrivacyControl = "globalPrivacyControl"
        public static let blockThirdPartyCookies = "blockThirdPartyCookies"
        public static let clearBrowsingDataOnExit = "clearBrowsingDataOnExit"
        public static let dnsOverHttpsEnabled = "dnsOverHttpsEnabled"
        public static let sendDoNotTrack = "sendDoNotTrack"
    }

    /// Default browsing data selection used when `clearBrowsingDataOnExit` is enabled.
    public static let defaultExitCleanupOptions = ClearBrowsingDataOptions(
        clearHistory: true,
        clearCookies: true,
        clearCache: true,
        clearDownloadHistory: true,
        timeRangeHours: nil
    )

    private let preferencesStore: BrowserPreferencesStore
    private let notificationCenter: NotificationCenter
    private let observerBox: PrivacyApplierObserverBox
    private var isObserving: Bool = false

    // MARK: - Live Privacy State

    public private(set) var safeBrowsingLevel: SafeBrowsingLevel
    public private(set) var dnsOverHttpsProvider: DnsOverHttpsProvider
    public private(set) var dnsOverHttpsEnabled: Bool
    public private(set) var sendDoNotTrack: Bool
    public private(set) var globalPrivacyControl: Bool
    public private(set) var blockThirdPartyCookies: Bool
    public private(set) var clearBrowsingDataOnExit: Bool
    public private(set) var exitCleanupOptions: ClearBrowsingDataOptions

    // MARK: - Observable Execution Telemetry

    public private(set) var lastAppliedBatch: CefPrivacyPreferenceBatch?
    public private(set) var lastGlobalPrivacyControlScript: String = ""
    public private(set) var lastClearReport: ClearBrowsingDataReport?
    public private(set) var exitCleanupExecutionCount: Int = 0

    // MARK: - Real Execution Closures

    /// Invoked whenever privacy preferences change and a fresh CEF preference batch is produced.
    public var onApplyCefPrivacyPreferences: (@MainActor (CefPrivacyPreferenceBatch) -> Void)?
    /// Invoked whenever privacy preferences change with the latest GPC injection script (empty when disabled).
    public var onApplyGlobalPrivacyControlScript: (@MainActor (String) -> Void)?
    /// Clears local browsing history entries on or after `cutoffDate` (`nil` = all time), returning removed count.
    public var onClearHistorySince: (@MainActor (Date?) -> Int)?
    /// Clears CEF cookies and/or cache on or after `cutoffDate` (`nil` = all time), returning actual cleared flags.
    public var onClearCookiesAndCacheSince: (
        @MainActor (_ cutoffDate: Date?, _ clearCookies: Bool, _ clearCache: Bool) -> (clearedCookies: Bool, clearedCache: Bool)
    )?
    /// Clears download history entries on or after `cutoffDate` (`nil` = all time), returning removed count.
    public var onClearDownloadsSince: (@MainActor (Date?) -> Int)?
    /// Invoked after any clear-browsing-data run (manual, notification-driven, or exit cleanup) completes.
    public var onDidCompleteClearBrowsingData: (@MainActor (ClearBrowsingDataReport) -> Void)?

    // MARK: - Lifecycle

    public init(
        preferencesStore: BrowserPreferencesStore = BrowserPreferencesStore(userDefaults: .standard),
        notificationCenter: NotificationCenter = .default,
        safeBrowsingLevel: SafeBrowsingLevel? = nil,
        dnsOverHttpsProvider: DnsOverHttpsProvider? = nil,
        dnsOverHttpsEnabled: Bool? = nil,
        sendDoNotTrack: Bool? = nil,
        globalPrivacyControl: Bool? = nil,
        blockThirdPartyCookies: Bool? = nil,
        clearBrowsingDataOnExit: Bool? = nil,
        exitCleanupOptions: ClearBrowsingDataOptions? = nil,
        onApplyCefPrivacyPreferences: (@MainActor (CefPrivacyPreferenceBatch) -> Void)? = nil,
        onApplyGlobalPrivacyControlScript: (@MainActor (String) -> Void)? = nil,
        onClearHistorySince: (@MainActor (Date?) -> Int)? = nil,
        onClearCookiesAndCacheSince: (
            @MainActor (_ cutoffDate: Date?, _ clearCookies: Bool, _ clearCache: Bool) -> (clearedCookies: Bool, clearedCache: Bool)
        )? = nil,
        onClearDownloadsSince: (@MainActor (Date?) -> Int)? = nil,
        onDidCompleteClearBrowsingData: (@MainActor (ClearBrowsingDataReport) -> Void)? = nil
    ) {
        self.preferencesStore = preferencesStore
        self.notificationCenter = notificationCenter
        self.observerBox = PrivacyApplierObserverBox(center: notificationCenter)

        let legacySafeBrowsing = preferencesStore.loadBool(
            forKey: BrowserPreferencesStore.Keys.safeBrowsingProtectionEnabled,
            default: true
        )
        self.safeBrowsingLevel = safeBrowsingLevel
            ?? preferencesStore.loadSafeBrowsingLevel(fallbackEnabled: legacySafeBrowsing)
        self.dnsOverHttpsProvider = dnsOverHttpsProvider
            ?? preferencesStore.loadDnsOverHttpsProvider()
        self.dnsOverHttpsEnabled = dnsOverHttpsEnabled
            ?? preferencesStore.loadBool(forKey: Keys.dnsOverHttpsEnabled, default: true)
        self.sendDoNotTrack = sendDoNotTrack
            ?? preferencesStore.loadBool(
                forKey: BrowserPreferencesStore.Keys.sendDoNotTrackHeader,
                default: true
            )
        self.globalPrivacyControl = globalPrivacyControl
            ?? preferencesStore.loadBool(forKey: Keys.globalPrivacyControl, default: true)
        self.blockThirdPartyCookies = blockThirdPartyCookies
            ?? Self.loadBlockThirdPartyCookies(from: preferencesStore)
        self.clearBrowsingDataOnExit = clearBrowsingDataOnExit
            ?? preferencesStore.loadBool(forKey: Keys.clearBrowsingDataOnExit, default: false)
        self.exitCleanupOptions = exitCleanupOptions
            ?? Self.loadExitCleanupOptions(from: preferencesStore)

        self.onApplyCefPrivacyPreferences = onApplyCefPrivacyPreferences
        self.onApplyGlobalPrivacyControlScript = onApplyGlobalPrivacyControlScript
        self.onClearHistorySince = onClearHistorySince
        self.onClearCookiesAndCacheSince = onClearCookiesAndCacheSince
        self.onClearDownloadsSince = onClearDownloadsSince
        self.onDidCompleteClearBrowsingData = onDidCompleteClearBrowsingData

        startObserving()
    }

    deinit {
        observerBox.removeAll()
    }

    // MARK: - Notification Observation (RAII)

    /// Begins observing privacy preference, clear-browsing-data, and Shields cookie broadcasts.
    /// Idempotent: calling when already observing is a no-op.
    public func startObserving() {
        guard !isObserving else { return }
        isObserving = true

        let privacyToken = notificationCenter.addObserver(
            forName: BrowserPreferencesBroadcast.didChangePrivacyPreferencesNotification,
            object: nil,
            queue: nil
        ) { [weak self] notification in
            guard let strongSelf = self else { return }
            let payload = Self.parsePrivacyNotification(notification)
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    strongSelf.handlePrivacyPreferencesNotification(payload)
                }
            } else {
                DispatchQueue.main.async { [weak strongSelf] in
                    MainActor.assumeIsolated {
                        strongSelf?.handlePrivacyPreferencesNotification(payload)
                    }
                }
            }
        }
        observerBox.add(privacyToken)

        let clearToken = notificationCenter.addObserver(
            forName: BrowserPreferencesBroadcast.didRequestClearBrowsingDataNotification,
            object: nil,
            queue: nil
        ) { [weak self] notification in
            guard let strongSelf = self,
                  let payload = Self.parseClearBrowsingDataNotification(notification)
            else {
                return
            }
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    strongSelf.handleClearBrowsingDataNotification(payload)
                }
            } else {
                DispatchQueue.main.async { [weak strongSelf] in
                    MainActor.assumeIsolated {
                        strongSelf?.handleClearBrowsingDataNotification(payload)
                    }
                }
            }
        }
        observerBox.add(clearToken)

        let shieldsToken = notificationCenter.addObserver(
            forName: BrowserPreferencesBroadcast.didChangeShieldsPreferencesNotification,
            object: nil,
            queue: nil
        ) { [weak self] notification in
            guard let strongSelf = self,
                  let payload = Self.parseShieldsCookieNotification(notification)
            else {
                return
            }
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    strongSelf.handleShieldsCookieNotification(payload)
                }
            } else {
                DispatchQueue.main.async { [weak strongSelf] in
                    MainActor.assumeIsolated {
                        strongSelf?.handleShieldsCookieNotification(payload)
                    }
                }
            }
        }
        observerBox.add(shieldsToken)
    }

    /// Explicitly unregisters all `NotificationCenter` observers immediately.
    public func stopObserving() {
        observerBox.removeAll()
        isObserving = false
    }

    // MARK: - Preference State Updates & Store Sync

    /// Reloads all privacy settings from `preferencesStore` and returns the resulting CEF batch.
    @discardableResult
    public func reloadFromStore() -> CefPrivacyPreferenceBatch {
        let legacySafeBrowsing = preferencesStore.loadBool(
            forKey: BrowserPreferencesStore.Keys.safeBrowsingProtectionEnabled,
            default: true
        )
        safeBrowsingLevel = preferencesStore.loadSafeBrowsingLevel(fallbackEnabled: legacySafeBrowsing)
        dnsOverHttpsProvider = preferencesStore.loadDnsOverHttpsProvider()
        dnsOverHttpsEnabled = preferencesStore.loadBool(forKey: Keys.dnsOverHttpsEnabled, default: true)
        sendDoNotTrack = preferencesStore.loadBool(
            forKey: BrowserPreferencesStore.Keys.sendDoNotTrackHeader,
            default: true
        )
        globalPrivacyControl = preferencesStore.loadBool(forKey: Keys.globalPrivacyControl, default: true)
        blockThirdPartyCookies = Self.loadBlockThirdPartyCookies(from: preferencesStore)
        clearBrowsingDataOnExit = preferencesStore.loadBool(forKey: Keys.clearBrowsingDataOnExit, default: false)
        exitCleanupOptions = Self.loadExitCleanupOptions(from: preferencesStore)
        return applyCurrentPreferences()
    }

    /// Updates one or more privacy preferences, persists them into `preferencesStore`,
    /// and immediately applies the refreshed CEF preference batch and GPC script.
    @discardableResult
    public func updatePreferences(
        safeBrowsingLevel: SafeBrowsingLevel? = nil,
        dnsOverHttpsProvider: DnsOverHttpsProvider? = nil,
        dnsOverHttpsEnabled: Bool? = nil,
        sendDoNotTrack: Bool? = nil,
        globalPrivacyControl: Bool? = nil,
        blockThirdPartyCookies: Bool? = nil,
        clearBrowsingDataOnExit: Bool? = nil,
        exitCleanupOptions: ClearBrowsingDataOptions? = nil
    ) -> CefPrivacyPreferenceBatch {
        if let safeBrowsingLevel {
            self.safeBrowsingLevel = safeBrowsingLevel
            preferencesStore.saveSafeBrowsingLevel(safeBrowsingLevel)
        }
        if let dnsOverHttpsProvider {
            self.dnsOverHttpsProvider = dnsOverHttpsProvider
            preferencesStore.saveDnsOverHttpsProvider(dnsOverHttpsProvider)
        }
        if let dnsOverHttpsEnabled {
            self.dnsOverHttpsEnabled = dnsOverHttpsEnabled
            preferencesStore.saveBool(dnsOverHttpsEnabled, forKey: Keys.dnsOverHttpsEnabled)
        }
        if let sendDoNotTrack {
            self.sendDoNotTrack = sendDoNotTrack
            preferencesStore.saveBool(sendDoNotTrack, forKey: BrowserPreferencesStore.Keys.sendDoNotTrackHeader)
        }
        if let globalPrivacyControl {
            self.globalPrivacyControl = globalPrivacyControl
            preferencesStore.saveBool(globalPrivacyControl, forKey: Keys.globalPrivacyControl)
        }
        if let blockThirdPartyCookies {
            self.blockThirdPartyCookies = blockThirdPartyCookies
            preferencesStore.saveBool(blockThirdPartyCookies, forKey: Keys.blockThirdPartyCookies)
        }
        if let clearBrowsingDataOnExit {
            self.clearBrowsingDataOnExit = clearBrowsingDataOnExit
            preferencesStore.saveBool(clearBrowsingDataOnExit, forKey: Keys.clearBrowsingDataOnExit)
        }
        if let exitCleanupOptions {
            self.exitCleanupOptions = exitCleanupOptions
            preferencesStore.saveCodable(
                PersistedExitCleanupOptions(options: exitCleanupOptions),
                forKey: Keys.clearOnExitOptions
            )
        }
        return applyCurrentPreferences()
    }

    /// Builds and dispatches the current CEF privacy preferences batch and GPC script to registered hooks.
    @discardableResult
    public func applyCurrentPreferences() -> CefPrivacyPreferenceBatch {
        let batch = buildCefPrivacyPreferences()
        let gpcScript = buildGlobalPrivacyControlScript(enabled: globalPrivacyControl)
        lastAppliedBatch = batch
        lastGlobalPrivacyControlScript = gpcScript
        onApplyCefPrivacyPreferences?(batch)
        onApplyGlobalPrivacyControlScript?(gpcScript)
        return batch
    }

    // MARK: - CEF Privacy Preferences Builder

    /// Builds the Chromium / CEF privacy preference batch from the current live state:
    /// - `safeBrowsingLevel` → `safebrowsing.enabled` + `safebrowsing.enhanced`
    /// - `dnsOverHttpsProvider` (+ `dnsOverHttpsEnabled`) → `dns_over_https.mode` + `dns_over_https.templates`
    /// - `sendDoNotTrack` → `enable_do_not_track`
    /// - `blockThirdPartyCookies` → `profile.block_third_party_cookies`
    public func buildCefPrivacyPreferences() -> CefPrivacyPreferenceBatch {
        let (safeBrowsingEnabled, safeBrowsingEnhanced): (Bool, Bool)
        switch safeBrowsingLevel {
        case .none:
            (safeBrowsingEnabled, safeBrowsingEnhanced) = (false, false)
        case .standard:
            (safeBrowsingEnabled, safeBrowsingEnhanced) = (true, false)
        case .enhanced:
            (safeBrowsingEnabled, safeBrowsingEnhanced) = (true, true)
        }

        let (dohMode, dohTemplates): (CefDnsOverHttpsMode, String)
        if !dnsOverHttpsEnabled {
            (dohMode, dohTemplates) = (.off, "")
        } else if let template = Self.dnsOverHttpsTemplate(for: dnsOverHttpsProvider) {
            (dohMode, dohTemplates) = (.secure, template)
        } else {
            (dohMode, dohTemplates) = (.automatic, "")
        }

        return CefPrivacyPreferenceBatch(
            safeBrowsingEnabled: safeBrowsingEnabled,
            safeBrowsingEnhanced: safeBrowsingEnhanced,
            dnsOverHttpsMode: dohMode.rawValue,
            dnsOverHttpsTemplates: dohTemplates,
            enableDoNotTrack: sendDoNotTrack,
            blockThirdPartyCookies: blockThirdPartyCookies,
            globalPrivacyControlEnabled: globalPrivacyControl
        )
    }

    /// Resolves the canonical DoH endpoint template URL for a given `DnsOverHttpsProvider`.
    public static func dnsOverHttpsTemplate(for provider: DnsOverHttpsProvider) -> String? {
        switch provider {
        case .osDefault:
            return nil
        case .cloudflare:
            return "https://cloudflare-dns.com/dns-query"
        case .google:
            return "https://dns.google/dns-query"
        case .quad9:
            return "https://dns.quad9.net/dns-query"
        case .nextDns:
            return "https://dns.nextdns.io/dns-query"
        }
    }

    // MARK: - Global Privacy Control Script

    /// Returns a safe, idempotent JavaScript snippet that defines `navigator.globalPrivacyControl = true`
    /// when `enabled` is `true`, or an empty string when disabled.
    public func buildGlobalPrivacyControlScript(enabled: Bool) -> String {
        guard enabled else {
            return ""
        }
        return """
        (() => {
          'use strict';
          try {
            if (typeof navigator === 'undefined' || navigator === null) { return; }
            const defineGpc = (target) => {
              if (!target) { return; }
              const desc = Object.getOwnPropertyDescriptor(target, 'globalPrivacyControl');
              if (desc && desc.configurable === false) { return; }
              Object.defineProperty(target, 'globalPrivacyControl', {
                get: () => true,
                enumerable: true,
                configurable: true
              });
            };
            if (typeof Navigator !== 'undefined' && Navigator.prototype) {
              defineGpc(Navigator.prototype);
            }
            defineGpc(navigator);
          } catch (_) {}
        })();
        """
    }

    /// Convenience overload using the applier's current `globalPrivacyControl` state.
    public func buildGlobalPrivacyControlScript() -> String {
        buildGlobalPrivacyControlScript(enabled: globalPrivacyControl)
    }

    // MARK: - Clear Browsing Data & Exit Cleanup

    /// Computes the inclusive cutoff timestamp for a given `timeRangeHours` (`nil` = all time).
    /// Non-positive values are clamped to `1` hour to match `BrowserWindowController` and `SettingsViewModel`.
    public static func computeCutoffDate(timeRangeHours: Int?, now: Date = Date()) -> Date? {
        guard let hours = timeRangeHours else {
            return nil
        }
        let clampedHours = max(1, hours)
        return now.addingTimeInterval(-TimeInterval(clampedHours) * 3600)
    }

    /// Executes real browsing data cleanup across injected closures according to `options` and `now`.
    @discardableResult
    public func executeClearBrowsingData(
        _ options: ClearBrowsingDataOptions,
        now: Date = Date()
    ) -> ClearBrowsingDataReport {
        executeClearBrowsingDataInternal(options, now: now, isExitCleanup: false)
    }

    /// Invoked by `PrismAppDelegate.applicationWillTerminate` to automatically clear configured
    /// browsing data when `clearBrowsingDataOnExit` is enabled.
    /// Returns `nil` when exit cleanup is disabled or when no data categories are selected.
    @discardableResult
    public func performExitCleanupIfConfigured(now: Date = Date()) -> ClearBrowsingDataReport? {
        guard clearBrowsingDataOnExit else {
            return nil
        }
        let options = exitCleanupOptions
        guard options.clearHistory
            || options.clearCookies
            || options.clearCache
            || options.clearDownloadHistory
        else {
            return nil
        }
        let report = executeClearBrowsingDataInternal(options, now: now, isExitCleanup: true)
        exitCleanupExecutionCount += 1
        return report
    }

    // MARK: - Private Implementation

    private func executeClearBrowsingDataInternal(
        _ options: ClearBrowsingDataOptions,
        now: Date,
        isExitCleanup: Bool
    ) -> ClearBrowsingDataReport {
        let cutoffDate = Self.computeCutoffDate(timeRangeHours: options.timeRangeHours, now: now)
        let hasAnySelection = options.clearHistory
            || options.clearCookies
            || options.clearCache
            || options.clearDownloadHistory

        guard hasAnySelection else {
            let emptyReport = ClearBrowsingDataReport(
                options: options,
                executedAt: now,
                cutoffDate: cutoffDate,
                clearedHistoryCount: 0,
                clearedCookies: false,
                clearedCache: false,
                clearedDownloadsCount: 0,
                didExecuteAnyAction: false,
                isExitCleanup: isExitCleanup
            )
            lastClearReport = emptyReport
            onDidCompleteClearBrowsingData?(emptyReport)
            return emptyReport
        }

        var clearedHistoryCount = 0
        var invokedAnyClosure = false

        if options.clearHistory, let clearHistory = onClearHistorySince {
            clearedHistoryCount = max(0, clearHistory(cutoffDate))
            invokedAnyClosure = true
        }

        var clearedCookies = false
        var clearedCache = false
        if (options.clearCookies || options.clearCache),
           let clearCookiesAndCache = onClearCookiesAndCacheSince
        {
            let result = clearCookiesAndCache(cutoffDate, options.clearCookies, options.clearCache)
            clearedCookies = options.clearCookies && result.clearedCookies
            clearedCache = options.clearCache && result.clearedCache
            invokedAnyClosure = true
        }

        var clearedDownloadsCount = 0
        if options.clearDownloadHistory, let clearDownloads = onClearDownloadsSince {
            clearedDownloadsCount = max(0, clearDownloads(cutoffDate))
            invokedAnyClosure = true
        }

        let report = ClearBrowsingDataReport(
            options: options,
            executedAt: now,
            cutoffDate: cutoffDate,
            clearedHistoryCount: clearedHistoryCount,
            clearedCookies: clearedCookies,
            clearedCache: clearedCache,
            clearedDownloadsCount: clearedDownloadsCount,
            didExecuteAnyAction: invokedAnyClosure,
            isExitCleanup: isExitCleanup
        )
        lastClearReport = report
        onDidCompleteClearBrowsingData?(report)
        return report
    }

    private func handlePrivacyPreferencesNotification(_ payload: PrivacyNotificationPayload) {
        if let level = payload.safeBrowsingLevel {
            safeBrowsingLevel = level
        }
        if let provider = payload.dnsOverHttpsProvider {
            dnsOverHttpsProvider = provider
        }
        if let enabled = payload.dnsOverHttpsEnabled {
            dnsOverHttpsEnabled = enabled
        }
        if let dnt = payload.sendDoNotTrack {
            sendDoNotTrack = dnt
        }
        if let gpc = payload.globalPrivacyControl {
            globalPrivacyControl = gpc
        }
        if let blockCookies = payload.blockThirdPartyCookies {
            blockThirdPartyCookies = blockCookies
        }
        if let clearOnExit = payload.clearBrowsingDataOnExit {
            clearBrowsingDataOnExit = clearOnExit
        }
        _ = applyCurrentPreferences()
    }

    private func handleClearBrowsingDataNotification(_ payload: ClearBrowsingDataNotificationPayload) {
        _ = executeClearBrowsingData(payload.options)
    }

    private func handleShieldsCookieNotification(_ payload: ShieldsCookieNotificationPayload) {
        let shouldBlock = Self.shouldBlockThirdPartyCookies(forCookieBlockingLevel: payload.cookieBlockingLevel)
        guard shouldBlock != blockThirdPartyCookies else { return }
        blockThirdPartyCookies = shouldBlock
        _ = applyCurrentPreferences()
    }

    /// Derives `profile.block_third_party_cookies` from `SettingsViewModel.cookieBlockingLevel`.
    public static func shouldBlockThirdPartyCookies(forCookieBlockingLevel rawLevel: String) -> Bool {
        switch rawLevel.trimmingCharacters(in: .whitespacesAndNewlines) {
        case "允許全部", "允許所有 Cookie", "allow", "allowAll":
            return false
        case "僅封鎖跨網站", "封鎖第三方 Cookie", "封鎖全部", "封鎖所有 Cookie", "blockThirdParty", "blockAll":
            return true
        default:
            return true
        }
    }

    private static func loadBlockThirdPartyCookies(from store: BrowserPreferencesStore) -> Bool {
        if let defaults = store.userDefaults, defaults.object(forKey: Keys.blockThirdPartyCookies) != nil {
            return defaults.bool(forKey: Keys.blockThirdPartyCookies)
        }
        if let defaults = store.userDefaults,
           let cookieLevel = defaults.string(forKey: Keys.legacyCookieBlockingLevel)
        {
            return shouldBlockThirdPartyCookies(forCookieBlockingLevel: cookieLevel)
        }
        return true
    }

    private static func loadExitCleanupOptions(from store: BrowserPreferencesStore) -> ClearBrowsingDataOptions {
        guard let defaults = store.userDefaults,
              defaults.data(forKey: Keys.clearOnExitOptions) != nil
        else {
            return defaultExitCleanupOptions
        }
        let persisted = store.loadCodable(
            PersistedExitCleanupOptions.self,
            forKey: Keys.clearOnExitOptions,
            default: PersistedExitCleanupOptions(options: defaultExitCleanupOptions)
        )
        return persisted.asClearOptions
    }

    private nonisolated static func parsePrivacyNotification(
        _ notification: Notification
    ) -> PrivacyNotificationPayload {
        let info = notification.userInfo
        let safeBrowsingLevel = (info?[BrowserPreferencesBroadcast.safeBrowsingLevelUserInfoKey] as? String)
            .flatMap(SafeBrowsingLevel.init(rawValue:))
        let dnsOverHttpsProvider = (info?[BrowserPreferencesBroadcast.dnsOverHttpsProviderUserInfoKey] as? String)
            .flatMap(DnsOverHttpsProvider.init(rawValue:))
        let dnsOverHttpsEnabled = info?[NotificationKeys.dnsOverHttpsEnabled] as? Bool
        let sendDoNotTrack = (info?[BrowserPreferencesBroadcast.sendDoNotTrackHeaderUserInfoKey] as? Bool)
            ?? (info?[NotificationKeys.sendDoNotTrack] as? Bool)
        let globalPrivacyControl = info?[NotificationKeys.globalPrivacyControl] as? Bool
        let blockThirdPartyCookies = info?[NotificationKeys.blockThirdPartyCookies] as? Bool
        let clearBrowsingDataOnExit = info?[NotificationKeys.clearBrowsingDataOnExit] as? Bool

        return PrivacyNotificationPayload(
            safeBrowsingLevel: safeBrowsingLevel,
            dnsOverHttpsProvider: dnsOverHttpsProvider,
            dnsOverHttpsEnabled: dnsOverHttpsEnabled,
            sendDoNotTrack: sendDoNotTrack,
            globalPrivacyControl: globalPrivacyControl,
            blockThirdPartyCookies: blockThirdPartyCookies,
            clearBrowsingDataOnExit: clearBrowsingDataOnExit
        )
    }

    private nonisolated static func parseClearBrowsingDataNotification(
        _ notification: Notification
    ) -> ClearBrowsingDataNotificationPayload? {
        guard let info = notification.userInfo, !info.isEmpty else {
            return nil
        }
        let clearHistory = info[BrowserPreferencesBroadcast.clearHistoryUserInfoKey] as? Bool
        let clearCookies = info[BrowserPreferencesBroadcast.clearCookiesUserInfoKey] as? Bool
        let clearCache = info[BrowserPreferencesBroadcast.clearCacheUserInfoKey] as? Bool
        let clearDownloadHistory = info[BrowserPreferencesBroadcast.clearDownloadHistoryUserInfoKey] as? Bool

        guard clearHistory != nil || clearCookies != nil || clearCache != nil || clearDownloadHistory != nil else {
            return nil
        }

        let timeRangeHours = info[BrowserPreferencesBroadcast.timeRangeHoursUserInfoKey] as? Int
        let options = ClearBrowsingDataOptions(
            clearHistory: clearHistory ?? false,
            clearCookies: clearCookies ?? false,
            clearCache: clearCache ?? false,
            clearDownloadHistory: clearDownloadHistory ?? false,
            timeRangeHours: timeRangeHours
        )
        return ClearBrowsingDataNotificationPayload(options: options)
    }

    private nonisolated static func parseShieldsCookieNotification(
        _ notification: Notification
    ) -> ShieldsCookieNotificationPayload? {
        guard let level = notification.userInfo?[BrowserPreferencesBroadcast.cookieBlockingLevelUserInfoKey] as? String else {
            return nil
        }
        return ShieldsCookieNotificationPayload(cookieBlockingLevel: level)
    }
}
