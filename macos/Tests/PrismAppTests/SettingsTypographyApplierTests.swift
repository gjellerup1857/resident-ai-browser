import Foundation
import PrismAppCore
import SwiftUI
import Testing

@Suite("Settings Typography & Zoom Applier Tests")
@MainActor
struct SettingsTypographyApplierTests {

    // MARK: - 1. All 5 FontSizePreset Scale Factors & Dynamic Typography Scale

    @Test("All 5 FontSizePreset tiers map to exact UI scale factors and scale base sizes accurately")
    func fivePresetScaleFactorsAndScaledCalculation() {
        let expectedScales: [(FontSizePreset, CGFloat, DynamicTypeSize)] = [
            (.verySmall, 0.85, .xSmall),
            (.small, 0.92, .small),
            (.medium, 1.0, .large),
            (.large, 1.14, .xxLarge),
            (.veryLarge, 1.28, .xxxLarge),
        ]

        let center = NotificationCenter()
        let scale = BrowserInterfaceTypographyScale(
            preferencesStore: BrowserPreferencesStore(userDefaults: nil),
            notificationCenter: center
        )

        #expect(scale.fontSizePreset == .medium)
        #expect(scale.defaultFontSizePt == 16)
        #expect(scale.minimumFontSizePt == 0)
        #expect(scale.defaultFontFamily == .system)
        #expect(scale.defaultPageZoomPercent == 100)
        #expect(scale.uiScaleFactor == 1.0)
        #expect(scale.resolvedDefaultFont == nil)

        for (preset, expectedFactor, expectedDynamicType) in expectedScales {
            #expect(BrowserInterfaceTypographyScale.uiScaleFactor(for: preset) == expectedFactor)
            #expect(BrowserInterfaceTypographyScale.dynamicTypeSize(for: preset) == expectedDynamicType)

            scale.apply(fontSizePreset: preset)
            #expect(scale.fontSizePreset == preset)
            #expect(scale.defaultFontSizePt == preset.pointSize)
            #expect(abs(scale.uiScaleFactor - expectedFactor) < 0.0001)
            #expect(scale.dynamicTypeSize == expectedDynamicType)
            #expect(abs(scale.scaled(20) - (20 * expectedFactor)) < 0.0001)
            #expect(scale.scaled(0) == 0)
            #expect(scale.scaled(-12) == 0)
            #expect(scale.metrics.uiScaleFactor == expectedFactor)
            #expect(scale.metrics.fontSizePreset == preset)

            if preset == .medium {
                #expect(scale.resolvedDefaultFont == nil)
            } else {
                #expect(scale.resolvedDefaultFont != nil)
            }
        }
    }

    @Test("SwiftUI .prismDynamicTypography() modifier attaches cleanly without side effects")
    func swiftUIDynamicTypographyModifierConstructs() {
        let scale = BrowserInterfaceTypographyScale(
            preferencesStore: BrowserPreferencesStore(userDefaults: nil),
            notificationCenter: NotificationCenter()
        )
        scale.apply(fontSizePreset: .large, defaultFontFamily: .georgia)

        let view = Text("Project Prism")
            .prismScaledFont(size: 16, weight: .semibold, scale: scale)
            .prismDynamicTypography(scale)

        _ = view
        #expect(scale.uiScaleFactor == 1.14)
        #expect(scale.metrics.defaultFontFamily == .georgia)
    }

    // MARK: - 2. Webpage Typography CSS Generation & Clean Removal

    @Test("Webpage typography CSS returns empty string on default settings and generates icon-safe CSS on overrides")
    func webpageTypographyCSSGenerationAndRemoval() {
        let defaultCSS = TypographyAndZoomApplier.buildWebpageTypographyCSS(
            preset: .medium,
            defaultFontSizePt: 16,
            minimumFontSizePt: 0,
            fontFamily: .system
        )
        #expect(defaultCSS.isEmpty)

        let removalJS = TypographyAndZoomApplier.buildStyleInjectionJavaScript(css: defaultCSS)
        #expect(removalJS.contains(TypographyAndZoomApplier.injectedStyleElementID))
        #expect(removalJS.contains("removeChild"))

        let presetExpectations: [(FontSizePreset, Int, String)] = [
            (.verySmall, 12, "75%"),
            (.small, 14, "87.5%"),
            (.large, 20, "125%"),
            (.veryLarge, 24, "150%"),
        ]

        for (preset, pt, expectedPercent) in presetExpectations {
            let css = TypographyAndZoomApplier.buildWebpageTypographyCSS(
                preset: preset,
                defaultFontSizePt: pt,
                minimumFontSizePt: 0,
                fontFamily: .system
            )
            #expect(!css.isEmpty)
            #expect(css.contains("html { font-size: \(expectedPercent) !important; }"))
            #expect(css.contains("body { font-size: 1rem !important; }"))
            #expect(css.contains(":not(.fa)"))
            #expect(css.contains(":not(.material-icons)"))
            #expect(css.contains(":not([class*=\"icon\"])"))
            #expect(!css.contains("font-family:"))

            let injectJS = TypographyAndZoomApplier.buildStyleInjectionJavaScript(css: css)
            #expect(injectJS.contains(TypographyAndZoomApplier.injectedStyleElementID))
            #expect(injectJS.contains("createElement(\"style\")"))
            #expect(injectJS.contains(expectedPercent))
        }
    }

    // MARK: - 3. Font Family Mapping (All Families Including System, Sans, Serif, Mono)

    @Test("Font family CSS mapping resolves all configured font families and preserves icon/code exclusions")
    func fontFamilyMappingsAndCSSRules() {
        #expect(TypographyAndZoomApplier.cssFontFamilyStack(for: .system) == nil)

        let familyExpectations: [(DefaultFontFamily, String, Bool)] = [
            (.pingFangTC, "PingFang TC", true),
            (.helveticaNeue, "Helvetica Neue", true),
            (.georgia, "Georgia", true),
            (.timesNewRoman, "Times New Roman", true),
            (.sfMono, "SF Mono", false),
        ]

        for (family, expectedToken, excludesCodeElements) in familyExpectations {
            let stack = TypographyAndZoomApplier.cssFontFamilyStack(for: family)
            #expect(stack != nil)
            #expect(stack?.contains(expectedToken) == true)

            let css = TypographyAndZoomApplier.buildWebpageTypographyCSS(
                preset: .medium,
                defaultFontSizePt: 16,
                minimumFontSizePt: 0,
                fontFamily: family
            )
            #expect(css.contains("html, body { font-family:"))
            #expect(css.contains(expectedToken))
            #expect(css.contains(":not(.fa)"))
            #expect(css.contains(":not(.material-icons)"))
            #expect(css.contains(":not([class*=\"icon\"])"))
            #expect(!css.contains("html { font-size:"))

            if excludesCodeElements {
                #expect(css.contains(":not(code):not(pre)"))
            } else {
                #expect(css.contains("code, pre, kbd, samp"))
            }
        }
    }

    // MARK: - 4. Minimum Font Size & CEF Zoom Level Conversion

    @Test("Minimum font size generates max(...) CSS floor and clears when returned to zero")
    func minimumFontSizeOverrideAndRevert() {
        let minOnlyCSS = TypographyAndZoomApplier.buildWebpageTypographyCSS(
            preset: .medium,
            defaultFontSizePt: 16,
            minimumFontSizePt: 14,
            fontFamily: .system
        )
        #expect(minOnlyCSS.contains("max(1em, 14px)"))
        #expect(minOnlyCSS.contains(":not(.material-icons)"))

        let combinedCSS = TypographyAndZoomApplier.buildWebpageTypographyCSS(
            preset: .large,
            defaultFontSizePt: 20,
            minimumFontSizePt: 15,
            fontFamily: .georgia
        )
        #expect(combinedCSS.contains("html { font-size: 125% !important; }"))
        #expect(combinedCSS.contains("max(1rem, 15px)"))
        #expect(combinedCSS.contains("Georgia"))

        let clampedMinCSS = TypographyAndZoomApplier.buildWebpageTypographyCSS(
            preset: .medium,
            defaultFontSizePt: 16,
            minimumFontSizePt: 99,
            fontFamily: .system
        )
        #expect(clampedMinCSS.contains("max(1em, 36px)"))

        let revertedCSS = TypographyAndZoomApplier.buildWebpageTypographyCSS(
            preset: .medium,
            defaultFontSizePt: 16,
            minimumFontSizePt: 0,
            fontFamily: .system
        )
        #expect(revertedCSS.isEmpty)
    }

    @Test("CEF zoom level conversion applies log(clamped/100.0)/log(1.2) with [25, 500] clamping")
    func cefZoomLevelConversionAndClamping() {
        #expect(TypographyAndZoomApplier.cefZoomLevel(forPercent: 100) == 0.0)
        #expect(abs(TypographyAndZoomApplier.cefZoomLevel(forPercent: 120) - 1.0) < 0.000001)

        let expected150 = log(1.5) / log(1.2)
        #expect(abs(TypographyAndZoomApplier.cefZoomLevel(forPercent: 150) - expected150) < 0.000001)

        let expected50 = log(0.5) / log(1.2)
        #expect(abs(TypographyAndZoomApplier.cefZoomLevel(forPercent: 50) - expected50) < 0.000001)

        // Clamping lower bound (<= 25%) and upper bound (>= 500%)
        let expected25 = log(0.25) / log(1.2)
        let expected500 = log(5.0) / log(1.2)
        #expect(abs(TypographyAndZoomApplier.cefZoomLevel(forPercent: 5) - expected25) < 0.000001)
        #expect(abs(TypographyAndZoomApplier.cefZoomLevel(forPercent: 25) - expected25) < 0.000001)
        #expect(abs(TypographyAndZoomApplier.cefZoomLevel(forPercent: 500) - expected500) < 0.000001)
        #expect(abs(TypographyAndZoomApplier.cefZoomLevel(forPercent: 999) - expected500) < 0.000001)
    }

    // MARK: - 5. Live NotificationCenter Broadcast Callbacks & RAII Cleanup

    @Test("Preferences broadcasts synchronously trigger CEF font, live-tab CSS, zoom callbacks and UI scale updates")
    func notificationBroadcastsTriggerLiveCallbacks() {
        let center = NotificationCenter()
        let prefsStore = BrowserPreferencesStore(userDefaults: nil)
        let scale = BrowserInterfaceTypographyScale(
            preferencesStore: prefsStore,
            notificationCenter: center
        )

        var appliedCefPrefs: [(Int, Int, DefaultFontFamily)] = []
        var injectedCSSHistory: [String] = []
        var appliedZoomPercents: [Int] = []

        var applier: TypographyAndZoomApplier? = TypographyAndZoomApplier(
            preferencesStore: prefsStore,
            notificationCenter: center,
            typographyScale: scale,
            onApplyCefFontPreferences: { defaultPt, minPt, family in
                appliedCefPrefs.append((defaultPt, minPt, family))
            },
            onInjectCSSAcrossLiveTabs: { css in
                injectedCSSHistory.append(css)
            },
            onApplyZoomPercentAcrossLiveTabs: { zoomPercent in
                appliedZoomPercents.append(zoomPercent)
            }
        )
        #expect(applier != nil)

        // 1. Change font size to .veryLarge (24pt) and zoom to 125%
        BrowserPreferencesBroadcast.postDefaultZoomChanged(
            zoomPercent: 125,
            fontSizePt: 24,
            fontSizePreset: .veryLarge,
            center: center
        )
        #expect(scale.fontSizePreset == .veryLarge)
        #expect(scale.defaultFontSizePt == 24)
        #expect(scale.defaultPageZoomPercent == 125)
        #expect(scale.uiScaleFactor == 1.28)
        #expect(appliedZoomPercents == [125])
        #expect(appliedCefPrefs.count == 1)
        #expect(appliedCefPrefs.last?.0 == 24)
        #expect(appliedCefPrefs.last?.1 == 0)
        #expect(appliedCefPrefs.last?.2 == .system)
        #expect(injectedCSSHistory.count == 1)
        #expect(injectedCSSHistory.last?.contains("150%") == true)

        // 2. Change font family via content preferences broadcast
        BrowserPreferencesBroadcast.postContentPreferencesChanged(
            newTabUseAuroraBackground: true,
            newTabShowStatsCard: true,
            newTabShowQuickAccessCard: true,
            mediaAutoplayPolicy: .blockAudio,
            youtubeLive4xGuardEnabled: true,
            autoReaderModeEnabled: false,
            defaultFontFamily: .pingFangTC,
            center: center
        )
        #expect(scale.defaultFontFamily == .pingFangTC)
        #expect(appliedCefPrefs.count == 2)
        #expect(appliedCefPrefs.last?.2 == .pingFangTC)
        #expect(injectedCSSHistory.count == 2)
        #expect(injectedCSSHistory.last?.contains("PingFang TC") == true)

        // 3. Change minimum font size via accessibility broadcast
        BrowserPreferencesBroadcast.postAccessibilityPreferencesChanged(
            highlightKeyboardFocus: false,
            respectReduceMotion: false,
            caretBrowsingEnabled: false,
            minimumFontSizePt: 16,
            center: center
        )
        #expect(scale.minimumFontSizePt == 16)
        #expect(appliedCefPrefs.count == 3)
        #expect(appliedCefPrefs.last?.1 == 16)
        #expect(injectedCSSHistory.count == 3)
        #expect(injectedCSSHistory.last?.contains("max(1rem, 16px)") == true)

        // 4. Revert everything back to defaults -> CSS MUST revert to empty string ""
        BrowserPreferencesBroadcast.postDefaultZoomChanged(
            zoomPercent: 100,
            fontSizePt: 16,
            fontSizePreset: .medium,
            center: center
        )
        BrowserPreferencesBroadcast.postContentPreferencesChanged(
            newTabUseAuroraBackground: true,
            newTabShowStatsCard: true,
            newTabShowQuickAccessCard: true,
            mediaAutoplayPolicy: .blockAudio,
            youtubeLive4xGuardEnabled: true,
            autoReaderModeEnabled: false,
            defaultFontFamily: .system,
            center: center
        )
        BrowserPreferencesBroadcast.postAccessibilityPreferencesChanged(
            highlightKeyboardFocus: false,
            respectReduceMotion: false,
            caretBrowsingEnabled: false,
            minimumFontSizePt: 0,
            center: center
        )

        #expect(scale.fontSizePreset == .medium)
        #expect(scale.defaultFontSizePt == 16)
        #expect(scale.minimumFontSizePt == 0)
        #expect(scale.defaultFontFamily == .system)
        #expect(scale.defaultPageZoomPercent == 100)
        #expect(scale.uiScaleFactor == 1.0)
        #expect(appliedZoomPercents == [125, 100])
        #expect(injectedCSSHistory.last == "")
        #expect(applier?.lastAppliedWebpageCSS == "")

        // 5. Deallocate applier and verify RAII observer box prevents stale callbacks
        let cefCountBeforeDealloc = appliedCefPrefs.count
        let cssCountBeforeDealloc = injectedCSSHistory.count
        let zoomCountBeforeDealloc = appliedZoomPercents.count
        applier = nil

        BrowserPreferencesBroadcast.postDefaultZoomChanged(
            zoomPercent: 175,
            fontSizePt: 20,
            fontSizePreset: .large,
            center: center
        )
        #expect(appliedCefPrefs.count == cefCountBeforeDealloc)
        #expect(injectedCSSHistory.count == cssCountBeforeDealloc)
        #expect(appliedZoomPercents.count == zoomCountBeforeDealloc)
        // The still-alive scale continues observing cleanly
        #expect(scale.fontSizePreset == .large)
        #expect(scale.defaultPageZoomPercent == 175)
    }
}
