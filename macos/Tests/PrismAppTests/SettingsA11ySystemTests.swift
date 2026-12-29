import Foundation
import PrismAppCore
import Testing

@Suite("Accessibility & System Settings Applier (SET-08) Unit Tests")
@MainActor
struct SettingsA11ySystemTests {
    // MARK: - 1. Accessibility CSS Combinations & Clean All-Off Teardown

    @Test("Default all-disabled accessibility state builds empty CSS and generates clean removal script")
    func allDisabledAccessibilityBuildsEmptyCSS() {
        let center = NotificationCenter()
        let applier = AccessibilityAndSystemApplier(
            preferencesStore: BrowserPreferencesStore(userDefaults: nil),
            notificationCenter: center,
            systemReduceMotionProvider: { false }
        )

        #expect(applier.highContrastEnabled == false)
        #expect(applier.highlightKeyboardFocus == false)
        #expect(applier.reduceMotionEnabled == false)
        #expect(applier.liveCaptionsEnabled == false)
        #expect(applier.captionTextSize == .medium)
        #expect(applier.buildAccessibilityCSS().isEmpty)

        let removalScript = applier.buildAccessibilityInjectionScript()
        #expect(removalScript.contains(AccessibilityAndSystemApplier.accessibilityStyleAttribute))
        #expect(removalScript.contains("removeChild"))
        #expect(!removalScript.contains("data-prism-cosmetic"))
        #expect(!removalScript.contains("data-prism-ext-css"))
    }

    @Test("High contrast, keyboard focus highlight, reduce motion, and live captions compose cleanly and tear down to empty")
    func accessibilityCSSAllCombinationsAndTeardown() {
        let applier = AccessibilityAndSystemApplier(
            preferencesStore: BrowserPreferencesStore(userDefaults: nil),
            notificationCenter: NotificationCenter(),
            systemReduceMotionProvider: { false }
        )

        // 1. High Contrast only
        applier.applyAccessibilityState(
            AccessibilityPreferencesState(highContrastEnabled: true)
        )
        let highContrastCSS = applier.buildAccessibilityCSS()
        #expect(highContrastCSS.contains("text-decoration: underline !important;"))
        #expect(highContrastCSS.contains("border: 1.5px solid currentColor !important;"))
        #expect(!highContrastCSS.contains("#6366F1"))
        #expect(!highContrastCSS.contains("animation-duration"))
        #expect(!highContrastCSS.contains("video::cue"))

        // 2. Highlight Keyboard Focus only (exact indigo 3px outline rule)
        applier.applyAccessibilityState(
            AccessibilityPreferencesState(highlightKeyboardFocus: true)
        )
        let focusCSS = applier.buildAccessibilityCSS()
        #expect(focusCSS.contains(":focus-visible"))
        #expect(focusCSS.contains("outline: 3px solid #6366F1 !important;"))
        #expect(focusCSS.contains("outline-offset: 2px !important;"))
        #expect(!focusCSS.contains("animation-duration"))
        #expect(!focusCSS.contains("video::cue"))

        // 3. Reduce Motion only
        applier.applyAccessibilityState(
            AccessibilityPreferencesState(reduceMotionEnabled: true)
        )
        let reduceMotionCSS = applier.buildAccessibilityCSS()
        #expect(reduceMotionCSS.contains("animation-duration:"))
        #expect(reduceMotionCSS.contains("transition-duration:"))
        #expect(reduceMotionCSS.contains("scroll-behavior: auto !important;"))
        #expect(applier.prefersReducedMotion == true)
        #expect(applier.effectiveAppKitAnimationDuration(baseDuration: 0.22) == 0.0)

        // 4. All enabled simultaneously — focus highlight appears after high contrast so indigo outline wins cascade
        applier.applyAccessibilityState(
            AccessibilityPreferencesState(
                highContrastEnabled: true,
                highlightKeyboardFocus: true,
                reduceMotionEnabled: true,
                liveCaptionsEnabled: true,
                captionTextSize: .large
            )
        )
        let combinedCSS = applier.buildAccessibilityCSS()
        #expect(combinedCSS.contains("High Contrast"))
        #expect(combinedCSS.contains("outline: 3px solid #6366F1 !important;"))
        #expect(combinedCSS.contains("animation-duration:"))
        #expect(combinedCSS.contains("transition-duration:"))
        #expect(combinedCSS.contains("video::cue"))
        #expect(combinedCSS.contains("font-size: 1.35em !important;"))

        let highContrastRange = combinedCSS.range(of: "High Contrast")
        let focusRange = combinedCSS.range(of: "outline: 3px solid #6366F1 !important;")
        #expect(highContrastRange != nil && focusRange != nil)
        if let highContrastRange, let focusRange {
            #expect(highContrastRange.lowerBound < focusRange.lowerBound)
        }

        // 5. Turning everything back off returns empty string for zero-trace teardown
        applier.applyAccessibilityState(.allDisabled)
        #expect(applier.buildAccessibilityCSS() == "")
        #expect(applier.prefersReducedMotion == false)
        #expect(applier.effectiveAppKitAnimationDuration(baseDuration: 0.22) == 0.22)
    }

    @Test("All 4 CaptionTextSize presets map to exact em sizes with high-contrast dark background and white text")
    func allFourCaptionTextSizes() {
        let expectedSizes: [(CaptionTextSize, String)] = [
            (.small, "0.85em"),
            (.medium, "1.0em"),
            (.large, "1.35em"),
            (.extraLarge, "1.75em"),
        ]

        for (preset, expectedEm) in expectedSizes {
            #expect(AccessibilityAndSystemApplier.captionCueFontSize(for: preset) == expectedEm)

            // When liveCaptionsEnabled == true, every size (including .medium) emits video::cue styling
            let cssWithCaptionsEnabled = AccessibilityAndSystemApplier.buildAccessibilityCSS(
                for: AccessibilityPreferencesState(
                    liveCaptionsEnabled: true,
                    captionTextSize: preset
                )
            )
            #expect(cssWithCaptionsEnabled.contains("video::cue"))
            #expect(cssWithCaptionsEnabled.contains("font-size: \(expectedEm) !important;"))
            #expect(cssWithCaptionsEnabled.contains("color: #FFFFFF !important;"))
            #expect(cssWithCaptionsEnabled.contains("background-color: rgba(0, 0, 0, 0.88) !important;"))

            // When liveCaptionsEnabled == false, non-medium sizes still emit video::cue, while .medium stays empty
            let cssWithCaptionsDisabled = AccessibilityAndSystemApplier.buildAccessibilityCSS(
                for: AccessibilityPreferencesState(
                    liveCaptionsEnabled: false,
                    captionTextSize: preset
                )
            )
            if preset == .medium {
                #expect(cssWithCaptionsDisabled.isEmpty)
            } else {
                #expect(cssWithCaptionsDisabled.contains("video::cue"))
                #expect(cssWithCaptionsDisabled.contains("font-size: \(expectedEm) !important;"))
            }
        }
    }

    @Test("prefersReducedMotion honors both app preference and macOS system accessibility override")
    func prefersReducedMotionAppAndSystemIntegration() {
        let systemOverrideApplier = AccessibilityAndSystemApplier(
            preferencesStore: BrowserPreferencesStore(userDefaults: nil),
            notificationCenter: NotificationCenter(),
            initialAccessibilityState: .allDisabled,
            systemReduceMotionProvider: { true }
        )

        #expect(systemOverrideApplier.reduceMotionEnabled == false)
        #expect(systemOverrideApplier.prefersReducedMotion == true)
        #expect(systemOverrideApplier.effectiveAppKitAnimationDuration(baseDuration: 0.14) == 0.0)
        // In-page CSS stays empty unless user toggled app-level reduceMotionEnabled
        #expect(systemOverrideApplier.buildAccessibilityCSS().isEmpty)
    }

    // MARK: - 2. System Performance & Tab Hibernation Policy Computation

    @Test("Memory Saver and Energy Saver tighten idle hibernation thresholds and drive TabHibernationCoordinator directly")
    func memorySaverAndEnergySaverHibernationThresholds() {
        let center = NotificationCenter()
        let applier = AccessibilityAndSystemApplier(
            preferencesStore: BrowserPreferencesStore(userDefaults: nil),
            notificationCenter: center,
            initialSystemState: SystemPreferencesState(
                hardwareAccelerationEnabled: true,
                continueRunningInBackground: false,
                memorySaverMode: false,
                energySaverMode: false,
                isTabHibernationEnabled: true,
                tabHibernationIdleMinutes: 45
            )
        )

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("prism-a11y-hibernation-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let coordinator = TabHibernationCoordinator(
            store: TabHibernationStore(storageURL: tempDir.appendingPathComponent("hibernation.json")),
            memoryPressureMonitor: SystemMemoryPressureMonitor(),
            configuration: HibernationConfiguration()
        )

        var callbackConfigs: [HibernationConfiguration] = []
        applier.onUpdateTabHibernationConfig = { config in
            callbackConfigs.append(config)
        }

        // Binding immediately pushes baseline 45-minute config
        applier.bind(hibernationCoordinator: coordinator)
        #expect(coordinator.configuration.isEnabled == true)
        #expect(coordinator.configuration.idleTimeoutSeconds == TimeInterval(45 * 60))
        #expect(coordinator.configuration.warningEvictionCount == 1)
        #expect(coordinator.configuration.captureThumbnails == true)
        #expect(callbackConfigs.count == 1)

        // Enabling Memory Saver tightens 45 min -> min(45, 15) = 15 min and increases warning eviction count
        applier.setMemorySaverMode(true)
        #expect(coordinator.configuration.isEnabled == true)
        #expect(coordinator.configuration.idleTimeoutSeconds == TimeInterval(15 * 60))
        #expect(coordinator.configuration.warningEvictionCount == 2)
        #expect(coordinator.configuration.captureThumbnails == true)

        // If user explicitly configures a shorter timeout (e.g. 5 min), Memory Saver must NOT loosen it
        applier.applySystemState(
            SystemPreferencesState(
                memorySaverMode: true,
                energySaverMode: false,
                isTabHibernationEnabled: true,
                tabHibernationIdleMinutes: 5
            )
        )
        #expect(coordinator.configuration.idleTimeoutSeconds == TimeInterval(5 * 60))

        // Enabling Energy Saver tightens 45 min -> min(45, 10) = 10 min, disables hibernation thumbnails,
        // and enables background timer & animation throttling
        var capturedEnergyPolicies: [EnergySaverPolicy] = []
        applier.onUpdateEnergySaverPolicy = { policy in
            capturedEnergyPolicies.append(policy)
        }

        applier.applySystemState(
            SystemPreferencesState(
                memorySaverMode: false,
                energySaverMode: true,
                isTabHibernationEnabled: true,
                tabHibernationIdleMinutes: 45
            )
        )
        #expect(coordinator.configuration.isEnabled == true)
        #expect(coordinator.configuration.idleTimeoutSeconds == TimeInterval(10 * 60))
        #expect(coordinator.configuration.captureThumbnails == false)
        #expect(capturedEnergyPolicies.last?.isEnabled == true)
        #expect(capturedEnergyPolicies.last?.throttleBackgroundTabTimers == true)
        #expect(capturedEnergyPolicies.last?.throttleBackgroundAnimations == true)
        #expect(capturedEnergyPolicies.last?.backgroundAnimationFrameRateCapHz == 30)

        // Turning off hibernation, Memory Saver, and Energy Saver disables hibernation cleanly
        applier.applySystemState(
            SystemPreferencesState(
                memorySaverMode: false,
                energySaverMode: false,
                isTabHibernationEnabled: false,
                tabHibernationIdleMinutes: 30
            )
        )
        #expect(coordinator.configuration.isEnabled == false)
        #expect(coordinator.configuration.idleTimeoutSeconds == TimeInterval(30 * 60))
        #expect(coordinator.configuration.captureThumbnails == true)
        #expect(capturedEnergyPolicies.last?.isEnabled == false)
        #expect(capturedEnergyPolicies.last?.backgroundAnimationFrameRateCapHz == nil)

        // Even if base hibernation toggle was off, turning on Memory Saver activates hibernation at <= 15 min
        applier.setMemorySaverMode(true)
        #expect(coordinator.configuration.isEnabled == true)
        #expect(coordinator.configuration.idleTimeoutSeconds == TimeInterval(15 * 60))
    }

    // MARK: - 3. Background Residency & GPU Hardware Acceleration Restart Detection

    @Test("shouldTerminateAfterLastWindowClosed tracks continueRunningInBackground accurately")
    func backgroundResidencyAndTerminationPolicy() {
        let applier = AccessibilityAndSystemApplier(
            preferencesStore: BrowserPreferencesStore(userDefaults: nil),
            notificationCenter: NotificationCenter(),
            initialSystemState: SystemPreferencesState(continueRunningInBackground: false)
        )

        var observedTerminationFlags: [Bool] = []
        applier.onBackgroundRunningModeChanged = { shouldTerminate in
            observedTerminationFlags.append(shouldTerminate)
        }

        #expect(applier.continueRunningInBackground == false)
        #expect(applier.shouldTerminateAfterLastWindowClosed == true)

        applier.applySystemState(SystemPreferencesState(continueRunningInBackground: true))
        #expect(applier.continueRunningInBackground == true)
        #expect(applier.shouldTerminateAfterLastWindowClosed == false)
        #expect(observedTerminationFlags == [false])

        applier.applySystemState(SystemPreferencesState(continueRunningInBackground: false))
        #expect(applier.continueRunningInBackground == false)
        #expect(applier.shouldTerminateAfterLastWindowClosed == true)
        #expect(observedTerminationFlags == [false, true])
    }

    @Test("requiresRestartForHardwareAcceleration detects divergence from launch value and clears when reverted")
    func hardwareAccelerationRestartDetection() {
        let applier = AccessibilityAndSystemApplier(
            preferencesStore: BrowserPreferencesStore(userDefaults: nil),
            notificationCenter: NotificationCenter(),
            initialSystemState: SystemPreferencesState(hardwareAccelerationEnabled: true),
            initialLaunchHardwareAcceleration: true
        )

        // Pure truth table checks
        #expect(applier.requiresRestartForHardwareAcceleration(initialLaunchValue: true, currentValue: true) == false)
        #expect(applier.requiresRestartForHardwareAcceleration(initialLaunchValue: false, currentValue: false) == false)
        #expect(applier.requiresRestartForHardwareAcceleration(initialLaunchValue: true, currentValue: false) == true)
        #expect(applier.requiresRestartForHardwareAcceleration(initialLaunchValue: false, currentValue: true) == true)

        var hwEvents: [(Bool, Bool)] = []
        applier.onHardwareAccelerationPreferenceChanged = { enabled, requiresRestart in
            hwEvents.append((enabled, requiresRestart))
        }

        #expect(applier.requiresHardwareAccelerationRestart == false)

        // Toggling off diverges from launch value (true -> false) => restart required
        applier.applySystemState(SystemPreferencesState(hardwareAccelerationEnabled: false))
        #expect(applier.requiresHardwareAccelerationRestart == true)
        #expect(hwEvents.count == 1)
        #expect(hwEvents[0].0 == false && hwEvents[0].1 == true)

        // Reverting back to launch value (false -> true) => restart no longer required
        applier.applySystemState(SystemPreferencesState(hardwareAccelerationEnabled: true))
        #expect(applier.requiresHardwareAccelerationRestart == false)
        #expect(hwEvents.count == 2)
        #expect(hwEvents[1].0 == true && hwEvents[1].1 == false)
    }

    // MARK: - 4. NotificationCenter Live Wiring & Zero-Leak RAII Observer Box

    @Test("Observing accessibility, system, and hibernation broadcasts updates engine live and tears down cleanly on deinit")
    func liveBroadcastObservationsAndRAIITeardown() {
        let center = NotificationCenter()
        var appliedCSSHistory: [String] = []
        var appliedMinFonts: [Int] = []
        var updatedConfigs: [HibernationConfiguration] = []
        var terminateFlags: [Bool] = []
        var hwChanges: [(Bool, Bool)] = []

        do {
            let applier = AccessibilityAndSystemApplier(
                preferencesStore: BrowserPreferencesStore(userDefaults: nil),
                notificationCenter: center,
                initialLaunchHardwareAcceleration: true,
                systemReduceMotionProvider: { false }
            )
            #expect(applier.activeObserverCount == 3)

            applier.onApplyAccessibilityCSS = { css, _ in appliedCSSHistory.append(css) }
            applier.onApplyMinimumFontSize = { pt in appliedMinFonts.append(pt) }
            applier.onUpdateTabHibernationConfig = { config in updatedConfigs.append(config) }
            applier.onBackgroundRunningModeChanged = { flag in terminateFlags.append(flag) }
            applier.onHardwareAccelerationPreferenceChanged = { enabled, restart in
                hwChanges.append((enabled, restart))
            }

            // 1. Accessibility broadcast
            BrowserPreferencesBroadcast.postAccessibilityPreferencesChanged(
                highlightKeyboardFocus: true,
                respectReduceMotion: true,
                caretBrowsingEnabled: true,
                minimumFontSizePt: 16,
                highContrastEnabled: true,
                liveCaptionsEnabled: true,
                captionTextSize: .extraLarge,
                center: center
            )

            #expect(appliedCSSHistory.count == 1)
            #expect(appliedCSSHistory[0].contains("outline: 3px solid #6366F1 !important;"))
            #expect(appliedCSSHistory[0].contains("animation-duration:"))
            #expect(appliedCSSHistory[0].contains("font-size: 1.75em !important;"))
            #expect(appliedMinFonts == [16])
            #expect(applier.caretBrowsingEnabled == true)
            #expect(applier.prefersReducedMotion == true)

            // 2. System broadcast
            BrowserPreferencesBroadcast.postSystemPreferencesChanged(
                hardwareAccelerationEnabled: false,
                continueRunningInBackground: true,
                center: center
            )

            #expect(applier.shouldTerminateAfterLastWindowClosed == false)
            #expect(terminateFlags == [false])
            #expect(hwChanges.count == 1)
            #expect(hwChanges[0].0 == false && hwChanges[0].1 == true)

            // 3. Hibernation broadcast
            center.post(
                name: TabHibernationCoordinator.configurationDidChangeNotification,
                object: nil,
                userInfo: [
                    TabHibernationCoordinator.enabledUserInfoKey: true,
                    TabHibernationCoordinator.idleTimeoutSecondsUserInfoKey: TimeInterval(25 * 60),
                ]
            )
            #expect(updatedConfigs.last?.idleTimeoutSeconds == TimeInterval(25 * 60))
            #expect(updatedConfigs.last?.isEnabled == true)
        }

        // After `applier` goes out of scope, RAII observer box must have detached all observers.
        let cssCountAfterDeinit = appliedCSSHistory.count
        let terminateCountAfterDeinit = terminateFlags.count

        BrowserPreferencesBroadcast.postAccessibilityPreferencesChanged(
            highlightKeyboardFocus: false,
            respectReduceMotion: false,
            caretBrowsingEnabled: false,
            minimumFontSizePt: 12,
            highContrastEnabled: false,
            liveCaptionsEnabled: false,
            captionTextSize: .medium,
            center: center
        )
        BrowserPreferencesBroadcast.postSystemPreferencesChanged(
            hardwareAccelerationEnabled: true,
            continueRunningInBackground: false,
            center: center
        )

        #expect(appliedCSSHistory.count == cssCountAfterDeinit)
        #expect(terminateFlags.count == terminateCountAfterDeinit)
    }
}
