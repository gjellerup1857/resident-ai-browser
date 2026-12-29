import AppKit
import Foundation

// MARK: - Accessibility & System Preferences State Models

/// Snapshot of user-configurable accessibility settings driving in-page CSS injection,
/// minimum font enforcement, and AppKit reduced-motion behavior.
public struct AccessibilityPreferencesState: Sendable, Equatable {
    public var highContrastEnabled: Bool
    public var highlightKeyboardFocus: Bool
    public var reduceMotionEnabled: Bool
    public var caretBrowsingEnabled: Bool
    public var liveCaptionsEnabled: Bool
    public var captionTextSize: CaptionTextSize
    public var minimumFontSizePt: Int

    public init(
        highContrastEnabled: Bool = false,
        highlightKeyboardFocus: Bool = false,
        reduceMotionEnabled: Bool = false,
        caretBrowsingEnabled: Bool = false,
        liveCaptionsEnabled: Bool = false,
        captionTextSize: CaptionTextSize = .medium,
        minimumFontSizePt: Int = BrowserPreferencesStore.defaultMinimumFontSizePt
    ) {
        self.highContrastEnabled = highContrastEnabled
        self.highlightKeyboardFocus = highlightKeyboardFocus
        self.reduceMotionEnabled = reduceMotionEnabled
        self.caretBrowsingEnabled = caretBrowsingEnabled
        self.liveCaptionsEnabled = liveCaptionsEnabled
        self.captionTextSize = captionTextSize
        self.minimumFontSizePt = Self.clampMinimumFontSizePt(minimumFontSizePt)
    }

    /// Clean all-off baseline where `buildAccessibilityCSS()` produces an empty string
    /// for seamless teardown of injected `<style>` elements.
    public static let allDisabled = AccessibilityPreferencesState(
        highContrastEnabled: false,
        highlightKeyboardFocus: false,
        reduceMotionEnabled: false,
        caretBrowsingEnabled: false,
        liveCaptionsEnabled: false,
        captionTextSize: .medium,
        minimumFontSizePt: BrowserPreferencesStore.defaultMinimumFontSizePt
    )

    public static func clampMinimumFontSizePt(_ value: Int) -> Int {
        max(6, min(36, value))
    }
}

/// Snapshot of user-configurable system & performance settings driving tab hibernation,
/// background app lifecycle, energy throttling, and GPU restart detection.
public struct SystemPreferencesState: Sendable, Equatable {
    public static let defaultHibernationIdleMinutes: Int = 15
    public static let minHibernationIdleMinutes: Int = 1
    public static let maxHibernationIdleMinutes: Int = 120

    public var hardwareAccelerationEnabled: Bool
    public var continueRunningInBackground: Bool
    public var memorySaverMode: Bool
    public var energySaverMode: Bool
    public var isTabHibernationEnabled: Bool
    public var tabHibernationIdleMinutes: Int

    public init(
        hardwareAccelerationEnabled: Bool = true,
        continueRunningInBackground: Bool = false,
        memorySaverMode: Bool = false,
        energySaverMode: Bool = false,
        isTabHibernationEnabled: Bool = true,
        tabHibernationIdleMinutes: Int = SystemPreferencesState.defaultHibernationIdleMinutes
    ) {
        self.hardwareAccelerationEnabled = hardwareAccelerationEnabled
        self.continueRunningInBackground = continueRunningInBackground
        self.memorySaverMode = memorySaverMode
        self.energySaverMode = energySaverMode
        self.isTabHibernationEnabled = isTabHibernationEnabled
        self.tabHibernationIdleMinutes = Self.clampIdleMinutes(tabHibernationIdleMinutes)
    }

    public static func clampIdleMinutes(_ minutes: Int) -> Int {
        min(
            max(minutes, minHibernationIdleMinutes),
            maxHibernationIdleMinutes
        )
    }
}

/// Derived background animation and timer throttling policy computed from `energySaverMode`.
public struct EnergySaverPolicy: Sendable, Equatable {
    public let isEnabled: Bool
    public let throttleBackgroundTabTimers: Bool
    public let throttleBackgroundAnimations: Bool
    public let backgroundAnimationFrameRateCapHz: Int?
    public let disableHibernationThumbnails: Bool

    public init(
        isEnabled: Bool,
        throttleBackgroundTabTimers: Bool,
        throttleBackgroundAnimations: Bool,
        backgroundAnimationFrameRateCapHz: Int?,
        disableHibernationThumbnails: Bool
    ) {
        self.isEnabled = isEnabled
        self.throttleBackgroundTabTimers = throttleBackgroundTabTimers
        self.throttleBackgroundAnimations = throttleBackgroundAnimations
        self.backgroundAnimationFrameRateCapHz = backgroundAnimationFrameRateCapHz
        self.disableHibernationThumbnails = disableHibernationThumbnails
    }
}

// MARK: - RAII Notification Observer Box (Swift 6 Strict Concurrency, Zero Leaks)

/// Non-isolated RAII holder that deterministically detaches all `NotificationCenter`
/// observers on `deinit` without violating `@MainActor` isolation.
private final class AccessibilitySystemObserverBox: @unchecked Sendable {
    private let lock = NSLock()
    private let center: NotificationCenter
    private var tokens: [NSObjectProtocol] = []

    init(center: NotificationCenter) {
        self.center = center
    }

    var activeTokenCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return tokens.count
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

/// Additional non-isolated `UserDefaults` & `Notification.userInfo` keys for performance modes
/// not yet declared on `BrowserPreferencesStore.Keys`.
public enum AccessibilitySystemNotificationKeys: Sendable {
    public static let memorySaverModeDefaultsKey = "com.projectprism.browser.system.memorySaverMode"
    public static let energySaverModeDefaultsKey = "com.projectprism.browser.system.energySaverMode"
    public static let tabHibernationEnabledDefaultsKey = "com.projectprism.browser.tabHibernationEnabled"
    public static let tabHibernationIdleMinutesDefaultsKey = "com.projectprism.browser.tabHibernationIdleMinutes"

    public static let reduceMotionEnabledUserInfoKey = "reduceMotionEnabled"
    public static let memorySaverModeUserInfoKey = "memorySaverMode"
    public static let energySaverModeUserInfoKey = "energySaverMode"
    public static let isTabHibernationEnabledUserInfoKey = "isTabHibernationEnabled"
    public static let tabHibernationIdleMinutesUserInfoKey = "tabHibernationIdleMinutes"
}

// MARK: - Accessibility & System Settings Applier

/// Settings engine applier (SET-08) responsible for:
/// 1. Observing `BrowserPreferencesBroadcast.didChangeAccessibilityPreferencesNotification`,
///    `BrowserPreferencesBroadcast.didChangeSystemPreferencesNotification`, and
///    `TabHibernationCoordinator.configurationDidChangeNotification` via an RAII observer box.
/// 2. Generating real in-page accessibility CSS (`buildAccessibilityCSS()`) with clean empty-string
///    teardown, plus AppKit reduced-motion duration override (`prefersReducedMotion`).
/// 3. Computing effective system policies (`effectiveTabHibernationConfig()`, `effectiveEnergySaverPolicy()`,
///    `shouldTerminateAfterLastWindowClosed`, and `requiresRestartForHardwareAcceleration(...)`)
///    and driving `TabHibernationCoordinator` directly through callbacks or weak binding.
@MainActor
public final class AccessibilityAndSystemApplier {
    // MARK: - Policy Constants & Keys

    /// Dedicated `<style>` attribute isolating Prism accessibility CSS from
    /// Shields (`data-prism-cosmetic`), Remodeling (`data-prism-remodel`), and Extensions (`data-prism-ext-css`).
    public static let accessibilityStyleAttribute = "data-prism-a11y-css"

    /// Maximum idle threshold (in minutes) enforced when `memorySaverMode` is enabled.
    public static let memorySaverMaxIdleMinutes: Int = 15

    /// Maximum idle threshold (in minutes) enforced when `energySaverMode` is enabled.
    public static let energySaverMaxIdleMinutes: Int = 10

    /// Background animation frame-rate cap applied when `energySaverMode` is enabled.
    public static let energySaverBackgroundAnimationFPSCapHz: Int = 30

    /// Convenience alias to `AccessibilitySystemNotificationKeys`.
    public typealias ExtendedKeys = AccessibilitySystemNotificationKeys

    // MARK: - Accessibility State

    public private(set) var accessibilityState: AccessibilityPreferencesState

    public var highContrastEnabled: Bool {
        accessibilityState.highContrastEnabled
    }

    public var highlightKeyboardFocus: Bool {
        accessibilityState.highlightKeyboardFocus
    }

    public var reduceMotionEnabled: Bool {
        accessibilityState.reduceMotionEnabled
    }

    public var caretBrowsingEnabled: Bool {
        accessibilityState.caretBrowsingEnabled
    }

    public var liveCaptionsEnabled: Bool {
        accessibilityState.liveCaptionsEnabled
    }

    public var captionTextSize: CaptionTextSize {
        accessibilityState.captionTextSize
    }

    public var minimumFontSizePt: Int {
        accessibilityState.minimumFontSizePt
    }

    /// True when the user enabled in-app Reduce Motion OR macOS system Reduce Motion is active.
    /// AppKit animations should collapse to `0s` whenever this returns `true`.
    public var prefersReducedMotion: Bool {
        accessibilityState.reduceMotionEnabled || systemReduceMotionProvider()
    }

    /// Returns `0.0` when `prefersReducedMotion` is active, otherwise returns `max(0, baseDuration)`.
    public func effectiveAppKitAnimationDuration(baseDuration: TimeInterval) -> TimeInterval {
        prefersReducedMotion ? 0.0 : max(0.0, baseDuration)
    }

    // MARK: - System & Performance State

    public private(set) var systemState: SystemPreferencesState

    /// Hardware acceleration value recorded at app launch, used to determine if a relaunch is required.
    public let initialHardwareAccelerationEnabled: Bool

    public var hardwareAccelerationEnabled: Bool {
        systemState.hardwareAccelerationEnabled
    }

    public var continueRunningInBackground: Bool {
        systemState.continueRunningInBackground
    }

    public var memorySaverMode: Bool {
        systemState.memorySaverMode
    }

    public var energySaverMode: Bool {
        systemState.energySaverMode
    }

    public var isTabHibernationEnabled: Bool {
        systemState.isTabHibernationEnabled
    }

    public var tabHibernationIdleMinutes: Int {
        systemState.tabHibernationIdleMinutes
    }

    /// Directly drives `NSApplicationDelegate.applicationShouldTerminateAfterLastWindowClosed(_:)`.
    /// When `continueRunningInBackground` is enabled, closing the last window keeps the app resident.
    public var shouldTerminateAfterLastWindowClosed: Bool {
        !systemState.continueRunningInBackground
    }

    /// Convenience check comparing the launch-time GPU setting against the current preference.
    public var requiresHardwareAccelerationRestart: Bool {
        Self.requiresRestartForHardwareAcceleration(
            initialLaunchValue: initialHardwareAccelerationEnabled,
            currentValue: systemState.hardwareAccelerationEnabled
        )
    }

    // MARK: - Live Engine Callbacks

    /// Invoked whenever accessibility CSS changes (empty string indicates clean teardown).
    public var onApplyAccessibilityCSS: ((_ css: String, _ injectionScript: String) -> Void)?

    /// Invoked whenever `minimumFontSizePt` changes.
    public var onApplyMinimumFontSize: ((_ minimumFontSizePt: Int) -> Void)?

    /// Invoked whenever `prefersReducedMotion` state is re-evaluated.
    public var onApplyReduceMotion: ((_ prefersReducedMotion: Bool) -> Void)?

    /// Invoked whenever effective tab hibernation configuration changes, driving `TabHibernationCoordinator`.
    public var onUpdateTabHibernationConfig: ((_ configuration: HibernationConfiguration) -> Void)?

    /// Invoked whenever energy-saver throttling policy changes.
    public var onUpdateEnergySaverPolicy: ((_ policy: EnergySaverPolicy) -> Void)?

    /// Invoked whenever background resident mode changes.
    public var onBackgroundRunningModeChanged: ((_ shouldTerminateAfterLastWindowClosed: Bool) -> Void)?

    /// Invoked whenever hardware acceleration preference changes.
    public var onHardwareAccelerationPreferenceChanged: ((_ enabled: Bool, _ requiresRestart: Bool) -> Void)?

    // MARK: - Dependencies & Lifecycle

    private let preferencesStore: BrowserPreferencesStore
    private let notificationCenter: NotificationCenter
    private let observerBox: AccessibilitySystemObserverBox
    private let systemReduceMotionProvider: @MainActor () -> Bool
    private var baseHibernationConfiguration: HibernationConfiguration
    private weak var boundHibernationCoordinator: TabHibernationCoordinator?

    /// Diagnostic counter exposing currently registered RAII observer count.
    public var activeObserverCount: Int {
        observerBox.activeTokenCount
    }

    public init(
        preferencesStore: BrowserPreferencesStore = BrowserPreferencesStore(userDefaults: .standard),
        notificationCenter: NotificationCenter = .default,
        initialAccessibilityState: AccessibilityPreferencesState? = nil,
        initialSystemState: SystemPreferencesState? = nil,
        initialLaunchHardwareAcceleration: Bool? = nil,
        baseHibernationConfiguration: HibernationConfiguration = HibernationConfiguration(),
        systemReduceMotionProvider: @escaping @MainActor () -> Bool = {
            NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        },
        autoStartObserving: Bool = true
    ) {
        self.preferencesStore = preferencesStore
        self.notificationCenter = notificationCenter
        self.observerBox = AccessibilitySystemObserverBox(center: notificationCenter)
        self.baseHibernationConfiguration = baseHibernationConfiguration
        self.systemReduceMotionProvider = systemReduceMotionProvider

        let loadedA11y = initialAccessibilityState ?? Self.loadAccessibilityState(from: preferencesStore)
        let loadedSystem = initialSystemState ?? Self.loadSystemState(from: preferencesStore)

        self.accessibilityState = loadedA11y
        self.systemState = loadedSystem
        self.initialHardwareAccelerationEnabled = initialLaunchHardwareAcceleration
            ?? loadedSystem.hardwareAccelerationEnabled

        if autoStartObserving {
            startObserving()
        }
    }

    // MARK: - Observer Lifecycle (RAII)

    /// Registers `NotificationCenter` listeners for accessibility, system, and tab hibernation broadcasts.
    /// Safe to call repeatedly; existing tokens are cleanly removed before re-registering.
    public func startObserving() {
        observerBox.removeAll()

        let accessibilityToken = notificationCenter.addObserver(
            forName: BrowserPreferencesBroadcast.didChangeAccessibilityPreferencesNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let userInfo = notification.userInfo
            let highContrast = userInfo?[BrowserPreferencesBroadcast.highContrastEnabledUserInfoKey] as? Bool
            let keyboardFocus = userInfo?[BrowserPreferencesBroadcast.highlightKeyboardFocusUserInfoKey] as? Bool
            let explicitReduceMotion = userInfo?[AccessibilitySystemNotificationKeys.reduceMotionEnabledUserInfoKey] as? Bool
            let respectReduceMotion = userInfo?[BrowserPreferencesBroadcast.respectReduceMotionUserInfoKey] as? Bool
            let caretBrowsing = userInfo?[BrowserPreferencesBroadcast.caretBrowsingEnabledUserInfoKey] as? Bool
            let liveCaptions = userInfo?[BrowserPreferencesBroadcast.liveCaptionsEnabledUserInfoKey] as? Bool
            let rawCaptionSize = userInfo?[BrowserPreferencesBroadcast.captionTextSizeUserInfoKey] as? String
            let minFontPt = userInfo?[BrowserPreferencesBroadcast.minimumFontSizePtUserInfoKey] as? Int

            MainActor.assumeIsolated {
                guard let self else { return }
                var next = self.accessibilityState
                if let highContrast {
                    next.highContrastEnabled = highContrast
                }
                if let keyboardFocus {
                    next.highlightKeyboardFocus = keyboardFocus
                }
                if let reduceMotion = explicitReduceMotion ?? respectReduceMotion {
                    next.reduceMotionEnabled = reduceMotion
                }
                if let caretBrowsing {
                    next.caretBrowsingEnabled = caretBrowsing
                }
                if let liveCaptions {
                    next.liveCaptionsEnabled = liveCaptions
                }
                if let rawCaptionSize, let parsedSize = CaptionTextSize(rawValue: rawCaptionSize) {
                    next.captionTextSize = parsedSize
                }
                if let minFontPt {
                    next.minimumFontSizePt = AccessibilityPreferencesState.clampMinimumFontSizePt(minFontPt)
                }
                self.applyAccessibilityState(next)
            }
        }
        observerBox.add(accessibilityToken)

        let systemToken = notificationCenter.addObserver(
            forName: BrowserPreferencesBroadcast.didChangeSystemPreferencesNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let userInfo = notification.userInfo
            let hwAccel = userInfo?[BrowserPreferencesBroadcast.hardwareAccelerationEnabledUserInfoKey] as? Bool
            let continueBg = userInfo?[BrowserPreferencesBroadcast.continueRunningInBackgroundUserInfoKey] as? Bool
            let memorySaver = userInfo?[AccessibilitySystemNotificationKeys.memorySaverModeUserInfoKey] as? Bool
            let energySaver = userInfo?[AccessibilitySystemNotificationKeys.energySaverModeUserInfoKey] as? Bool
            let hibernationEnabled = userInfo?[AccessibilitySystemNotificationKeys.isTabHibernationEnabledUserInfoKey] as? Bool
            let hibernationMinutes = userInfo?[AccessibilitySystemNotificationKeys.tabHibernationIdleMinutesUserInfoKey] as? Int

            MainActor.assumeIsolated {
                guard let self else { return }
                var next = self.systemState
                if let hwAccel {
                    next.hardwareAccelerationEnabled = hwAccel
                }
                if let continueBg {
                    next.continueRunningInBackground = continueBg
                }
                if let memorySaver {
                    next.memorySaverMode = memorySaver
                }
                if let energySaver {
                    next.energySaverMode = energySaver
                }
                if let hibernationEnabled {
                    next.isTabHibernationEnabled = hibernationEnabled
                }
                if let hibernationMinutes {
                    next.tabHibernationIdleMinutes = SystemPreferencesState.clampIdleMinutes(hibernationMinutes)
                }
                self.applySystemState(next)
            }
        }
        observerBox.add(systemToken)

        let hibernationToken = notificationCenter.addObserver(
            forName: TabHibernationCoordinator.configurationDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let userInfo = notification.userInfo
            let isEnabled = userInfo?[TabHibernationCoordinator.enabledUserInfoKey] as? Bool
            let idleTimeoutSeconds = userInfo?[TabHibernationCoordinator.idleTimeoutSecondsUserInfoKey] as? TimeInterval

            MainActor.assumeIsolated {
                guard let self else { return }
                var next = self.systemState
                if let isEnabled {
                    next.isTabHibernationEnabled = isEnabled
                }
                if let idleTimeoutSeconds {
                    let minutes = Int((idleTimeoutSeconds / 60.0).rounded())
                    next.tabHibernationIdleMinutes = SystemPreferencesState.clampIdleMinutes(minutes)
                }
                self.applySystemState(next)
            }
        }
        observerBox.add(hibernationToken)
    }

    /// Detaches all `NotificationCenter` observers immediately.
    public func stopObserving() {
        observerBox.removeAll()
    }

    // MARK: - Direct State Updates & TabHibernationCoordinator Binding

    /// Binds a `TabHibernationCoordinator` weakly and immediately pushes the current effective config.
    public func bind(hibernationCoordinator: TabHibernationCoordinator?) {
        boundHibernationCoordinator = hibernationCoordinator
        if let coordinator = hibernationCoordinator {
            let effective = effectiveTabHibernationConfig()
            coordinator.updateConfiguration(effective)
            onUpdateTabHibernationConfig?(effective)
        }
    }

    /// Updates accessibility state directly and dispatches live CSS, font-size, and reduce-motion callbacks.
    public func applyAccessibilityState(_ newState: AccessibilityPreferencesState) {
        var sanitized = newState
        sanitized.minimumFontSizePt = AccessibilityPreferencesState.clampMinimumFontSizePt(
            newState.minimumFontSizePt
        )
        accessibilityState = sanitized

        let css = buildAccessibilityCSS()
        let script = buildAccessibilityInjectionScript()
        onApplyAccessibilityCSS?(css, script)
        onApplyMinimumFontSize?(sanitized.minimumFontSizePt)
        onApplyReduceMotion?(prefersReducedMotion)
    }

    /// Updates system & performance state directly and dispatches hibernation, energy-saver,
    /// background resident, and hardware-acceleration callbacks.
    public func applySystemState(_ newState: SystemPreferencesState) {
        var sanitized = newState
        sanitized.tabHibernationIdleMinutes = SystemPreferencesState.clampIdleMinutes(
            newState.tabHibernationIdleMinutes
        )
        systemState = sanitized

        let effectiveConfig = effectiveTabHibernationConfig()
        boundHibernationCoordinator?.updateConfiguration(effectiveConfig)
        onUpdateTabHibernationConfig?(effectiveConfig)
        onUpdateEnergySaverPolicy?(effectiveEnergySaverPolicy())
        onBackgroundRunningModeChanged?(shouldTerminateAfterLastWindowClosed)
        onHardwareAccelerationPreferenceChanged?(
            sanitized.hardwareAccelerationEnabled,
            requiresHardwareAccelerationRestart
        )
    }

    /// Updates `memorySaverMode`, persists it to the injected store, and re-applies effective policies.
    public func setMemorySaverMode(_ enabled: Bool) {
        preferencesStore.saveBool(enabled, forKey: ExtendedKeys.memorySaverModeDefaultsKey)
        var next = systemState
        next.memorySaverMode = enabled
        applySystemState(next)
    }

    /// Updates `energySaverMode`, persists it to the injected store, and re-applies effective policies.
    public func setEnergySaverMode(_ enabled: Bool) {
        preferencesStore.saveBool(enabled, forKey: ExtendedKeys.energySaverModeDefaultsKey)
        var next = systemState
        next.energySaverMode = enabled
        applySystemState(next)
    }

    /// Applies both current accessibility and system policies immediately (e.g., on window/tab init).
    public func applyAllCurrentPreferences() {
        applyAccessibilityState(accessibilityState)
        applySystemState(systemState)
    }

    // MARK: - Accessibility Real In-Page CSS Engine

    /// Maps `CaptionTextSize` presets to exact CSS `em` scales for `video::cue`.
    public static func captionCueFontSize(for size: CaptionTextSize) -> String {
        switch size {
        case .small:
            return "0.85em"
        case .medium:
            return "1.0em"
        case .large:
            return "1.35em"
        case .extraLarge:
            return "1.75em"
        }
    }

    /// Builds the composite in-page accessibility CSS stylesheet for the current accessibility settings.
    ///
    /// Returns an empty string (`""`) when all visual/motion/caption rules are disabled
    /// (`highContrastEnabled == false`, `highlightKeyboardFocus == false`, `reduceMotionEnabled == false`,
    /// `liveCaptionsEnabled == false`, and `captionTextSize == .medium`) so injected style tags can be
    /// cleanly removed without leaving residual overrides.
    public func buildAccessibilityCSS() -> String {
        Self.buildAccessibilityCSS(for: accessibilityState)
    }

    /// Pure stateless builder for in-page accessibility CSS.
    public static func buildAccessibilityCSS(for state: AccessibilityPreferencesState) -> String {
        var blocks: [String] = []

        if state.highContrastEnabled {
            blocks.append(
                """
                /* Prism A11y: High Contrast */
                :root {
                  forced-color-adjust: auto;
                }
                body, p, li, td, th, label, span, h1, h2, h3, h4, h5, h6 {
                  text-shadow: none !important;
                  -webkit-font-smoothing: antialiased !important;
                }
                a, a:visited {
                  text-decoration: underline !important;
                  text-decoration-thickness: 2px !important;
                  text-underline-offset: 2px !important;
                }
                input, textarea, select, button, [role="button"] {
                  border: 1.5px solid currentColor !important;
                }
                :focus-visible {
                  outline: 2px solid currentColor !important;
                  outline-offset: 2px !important;
                }
                """
            )
        }

        if state.highlightKeyboardFocus {
            blocks.append(
                """
                /* Prism A11y: Keyboard Focus Highlight */
                :focus-visible {
                  outline: 3px solid #6366F1 !important;
                  outline-offset: 2px !important;
                }
                """
            )
        }

        if state.reduceMotionEnabled {
            blocks.append(
                """
                /* Prism A11y: Reduce Motion */
                *, *::before, *::after {
                  animation-duration: 0.001ms !important;
                  animation-delay: 0s !important;
                  animation-iteration-count: 1 !important;
                  transition-duration: 0.001ms !important;
                  transition-delay: 0s !important;
                  scroll-behavior: auto !important;
                }
                """
            )
        }

        if state.liveCaptionsEnabled || state.captionTextSize != .medium {
            let cueFontSize = captionCueFontSize(for: state.captionTextSize)
            blocks.append(
                """
                /* Prism A11y: Live Captions */
                video::cue {
                  font-size: \(cueFontSize) !important;
                  color: #FFFFFF !important;
                  background-color: rgba(0, 0, 0, 0.88) !important;
                  text-shadow: 0 1px 2px rgba(0, 0, 0, 0.95) !important;
                  line-height: 1.35 !important;
                }
                """
            )
        }

        return blocks.joined(separator: "\n\n")
    }

    /// Builds an idempotent JavaScript snippet that injects or cleanly removes `<style data-prism-a11y-css="1">`
    /// without disturbing Shields (`data-prism-cosmetic`) or Extension (`data-prism-ext-css`) nodes.
    public func buildAccessibilityInjectionScript() -> String {
        Self.makeAccessibilityInjectionScript(css: buildAccessibilityCSS())
    }

    /// Pure stateless builder for idempotent accessibility CSS injection / clean teardown script.
    public static func makeAccessibilityInjectionScript(css: String) -> String {
        let encodedCSS: String
        if let data = try? JSONSerialization.data(withJSONObject: ["css": css], options: []),
           let json = String(data: data, encoding: .utf8)
        {
            encodedCSS = json
        } else {
            encodedCSS = #"{"css":""}"#
        }

        let attr = accessibilityStyleAttribute
        return """
        (function(payload){
          if (typeof document === "undefined" || !document.documentElement) { return { applied: false }; }
          var selector = 'style[\(attr)="1"]';
          var existing = document.querySelectorAll(selector);
          if (!payload.css || payload.css.length === 0) {
            for (var i = 0; i < existing.length; i++) {
              if (existing[i].parentNode) { existing[i].parentNode.removeChild(existing[i]); }
            }
            return { applied: false, removed: existing.length };
          }
          var styleEl = existing.length > 0 ? existing[0] : document.createElement('style');
          for (var j = 1; j < existing.length; j++) {
            if (existing[j].parentNode) { existing[j].parentNode.removeChild(existing[j]); }
          }
          styleEl.setAttribute('\(attr)', '1');
          styleEl.textContent = payload.css;
          if (!styleEl.parentNode) {
            (document.head || document.documentElement).appendChild(styleEl);
          }
          return { applied: true };
        })(\(encodedCSS));
        """
    }

    // MARK: - System & Performance Policy Computation

    /// Computes the effective `HibernationConfiguration` integrating:
    /// - `isTabHibernationEnabled`
    /// - `tabHibernationIdleMinutes`
    /// - `memorySaverMode` (forces hibernation on and tightens idle threshold to `min(idleMinutes, 15)` min,
    ///   increasing warning eviction count to at least `2`)
    /// - `energySaverMode` (forces hibernation on, tightens idle threshold to `min(idleMinutes, 10)` min,
    ///   and disables hibernation thumbnail rasterization to conserve GPU/battery)
    public func effectiveTabHibernationConfig(
        base: HibernationConfiguration? = nil
    ) -> HibernationConfiguration {
        Self.effectiveTabHibernationConfig(
            for: systemState,
            base: base ?? baseHibernationConfiguration
        )
    }

    /// Pure stateless computation of effective `HibernationConfiguration`.
    public static func effectiveTabHibernationConfig(
        for state: SystemPreferencesState,
        base: HibernationConfiguration = HibernationConfiguration()
    ) -> HibernationConfiguration {
        var effectiveMinutes = SystemPreferencesState.clampIdleMinutes(state.tabHibernationIdleMinutes)

        if state.memorySaverMode {
            effectiveMinutes = min(effectiveMinutes, memorySaverMaxIdleMinutes)
        }
        if state.energySaverMode {
            effectiveMinutes = min(effectiveMinutes, energySaverMaxIdleMinutes)
        }

        let effectiveEnabled = state.isTabHibernationEnabled
            || state.memorySaverMode
            || state.energySaverMode

        let effectiveWarningEvictionCount = state.memorySaverMode
            ? max(base.warningEvictionCount, 2)
            : base.warningEvictionCount

        let effectiveCaptureThumbnails = state.energySaverMode
            ? false
            : base.captureThumbnails

        return HibernationConfiguration(
            isEnabled: effectiveEnabled,
            idleTimeoutSeconds: TimeInterval(effectiveMinutes * 60),
            checkIntervalSeconds: base.checkIntervalSeconds,
            warningEvictionCount: effectiveWarningEvictionCount,
            captureThumbnails: effectiveCaptureThumbnails
        )
    }

    /// Computes the effective `EnergySaverPolicy` governing background tab timer throttling
    /// and background animation cadence.
    public func effectiveEnergySaverPolicy() -> EnergySaverPolicy {
        Self.effectiveEnergySaverPolicy(for: systemState)
    }

    /// Pure stateless computation of `EnergySaverPolicy`.
    public static func effectiveEnergySaverPolicy(for state: SystemPreferencesState) -> EnergySaverPolicy {
        if state.energySaverMode {
            return EnergySaverPolicy(
                isEnabled: true,
                throttleBackgroundTabTimers: true,
                throttleBackgroundAnimations: true,
                backgroundAnimationFrameRateCapHz: energySaverBackgroundAnimationFPSCapHz,
                disableHibernationThumbnails: true
            )
        }
        return EnergySaverPolicy(
            isEnabled: false,
            throttleBackgroundTabTimers: false,
            throttleBackgroundAnimations: false,
            backgroundAnimationFrameRateCapHz: nil,
            disableHibernationThumbnails: false
        )
    }

    /// Determines whether changing the GPU hardware acceleration setting requires restarting Prism.
    public func requiresRestartForHardwareAcceleration(
        initialLaunchValue: Bool,
        currentValue: Bool
    ) -> Bool {
        Self.requiresRestartForHardwareAcceleration(
            initialLaunchValue: initialLaunchValue,
            currentValue: currentValue
        )
    }

    /// Pure stateless check determining whether GPU hardware acceleration changed since launch.
    public static func requiresRestartForHardwareAcceleration(
        initialLaunchValue: Bool,
        currentValue: Bool
    ) -> Bool {
        initialLaunchValue != currentValue
    }

    // MARK: - Store Loaders

    private static func loadAccessibilityState(
        from store: BrowserPreferencesStore
    ) -> AccessibilityPreferencesState {
        AccessibilityPreferencesState(
            highContrastEnabled: store.loadBool(
                forKey: BrowserPreferencesStore.Keys.highContrastEnabled,
                default: false
            ),
            highlightKeyboardFocus: store.loadBool(
                forKey: BrowserPreferencesStore.Keys.highlightKeyboardFocus,
                default: false
            ),
            reduceMotionEnabled: store.loadBool(
                forKey: BrowserPreferencesStore.Keys.respectReduceMotion,
                default: false
            ),
            caretBrowsingEnabled: store.loadBool(
                forKey: BrowserPreferencesStore.Keys.caretBrowsingEnabled,
                default: false
            ),
            liveCaptionsEnabled: store.loadBool(
                forKey: BrowserPreferencesStore.Keys.liveCaptionsEnabled,
                default: false
            ),
            captionTextSize: store.loadCaptionTextSize(),
            minimumFontSizePt: store.loadMinimumFontSizePt()
        )
    }

    private static func loadSystemState(
        from store: BrowserPreferencesStore
    ) -> SystemPreferencesState {
        let isHibernationEnabled = store.loadBool(
            forKey: ExtendedKeys.tabHibernationEnabledDefaultsKey,
            default: true
        )
        let idleMinutes = store.loadInt(
            forKey: ExtendedKeys.tabHibernationIdleMinutesDefaultsKey,
            default: SystemPreferencesState.defaultHibernationIdleMinutes
        )

        return SystemPreferencesState(
            hardwareAccelerationEnabled: store.loadBool(
                forKey: BrowserPreferencesStore.Keys.hardwareAccelerationEnabled,
                default: true
            ),
            continueRunningInBackground: store.loadBool(
                forKey: BrowserPreferencesStore.Keys.continueRunningInBackground,
                default: false
            ),
            memorySaverMode: store.loadBool(
                forKey: ExtendedKeys.memorySaverModeDefaultsKey,
                default: false
            ),
            energySaverMode: store.loadBool(
                forKey: ExtendedKeys.energySaverModeDefaultsKey,
                default: false
            ),
            isTabHibernationEnabled: isHibernationEnabled,
            tabHibernationIdleMinutes: idleMinutes
        )
    }
}
