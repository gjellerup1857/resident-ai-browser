import Combine
import Foundation
import SwiftUI

// MARK: - RAII NotificationCenter Observer Box

/// Non-isolated RAII container ensuring `NotificationCenter` observer tokens are always
/// unregistered upon deallocation under Swift 6 strict concurrency.
private final class TypographyObserverBox: @unchecked Sendable {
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

// MARK: - Value-Type Snapshot for SwiftUI Environment Propagation

/// Immutable, `Sendable` snapshot of the active browser typography and zoom settings.
///
/// Propagated through SwiftUI's `EnvironmentValues.prismTypographyMetrics` so child views
/// (`SettingsView`, `BraveNewTabView`, internal management pages) automatically re-render
/// whenever the user changes the font size preset or font family.
public struct PrismTypographyMetrics: Sendable, Equatable {
    public let fontSizePreset: FontSizePreset
    public let defaultFontSizePt: Int
    public let minimumFontSizePt: Int
    public let defaultFontFamily: DefaultFontFamily
    public let defaultPageZoomPercent: Int
    public let uiScaleFactor: CGFloat

    public static let `default` = PrismTypographyMetrics(
        fontSizePreset: .medium,
        defaultFontSizePt: BrowserPreferencesStore.defaultFontSizePt,
        minimumFontSizePt: 0,
        defaultFontFamily: .system,
        defaultPageZoomPercent: BrowserPreferencesStore.defaultPageZoomPercent,
        uiScaleFactor: 1.0
    )

    public init(
        fontSizePreset: FontSizePreset,
        defaultFontSizePt: Int,
        minimumFontSizePt: Int,
        defaultFontFamily: DefaultFontFamily,
        defaultPageZoomPercent: Int,
        uiScaleFactor: CGFloat
    ) {
        self.fontSizePreset = fontSizePreset
        self.defaultFontSizePt = defaultFontSizePt
        self.minimumFontSizePt = minimumFontSizePt
        self.defaultFontFamily = defaultFontFamily
        self.defaultPageZoomPercent = defaultPageZoomPercent
        self.uiScaleFactor = uiScaleFactor
    }

    /// Scales a base point size using `uiScaleFactor`.
    public func scaled(_ baseSize: CGFloat) -> CGFloat {
        guard baseSize > 0 else { return 0 }
        return baseSize * uiScaleFactor
    }

    /// Resolves a SwiftUI `Font` matching the active font family and scaled point size.
    public func font(size baseSize: CGFloat, weight: Font.Weight = .regular) -> Font {
        let targetSize = scaled(baseSize)
        switch defaultFontFamily {
        case .system:
            return .system(size: targetSize, weight: weight, design: .default)
        case .pingFangTC:
            return .custom("PingFangTC-Regular", size: targetSize).weight(weight)
        case .helveticaNeue:
            return .custom("HelveticaNeue", size: targetSize).weight(weight)
        case .georgia:
            return .custom("Georgia", size: targetSize).weight(weight)
        case .timesNewRoman:
            return .custom("TimesNewRomanPSMT", size: targetSize).weight(weight)
        case .sfMono:
            return .system(size: targetSize, weight: weight, design: .monospaced)
        }
    }
}

private struct PrismTypographyMetricsEnvironmentKey: EnvironmentKey {
    static let defaultValue: PrismTypographyMetrics = .default
}

public extension EnvironmentValues {
    /// Active browser interface typography metrics propagated by `.prismDynamicTypography()`.
    var prismTypographyMetrics: PrismTypographyMetrics {
        get { self[PrismTypographyMetricsEnvironmentKey.self] }
        set { self[PrismTypographyMetricsEnvironmentKey.self] = newValue }
    }
}

// MARK: - Observable Interface Typography Scale

/// `@MainActor` observable typography scale synchronizing native SwiftUI browser pages
/// (`SettingsView`, `BraveNewTabView`, internal management pages) with `BrowserPreferencesStore`
/// and live `BrowserPreferencesBroadcast` notifications.
@MainActor
public final class BrowserInterfaceTypographyScale: ObservableObject {
    /// Shared singleton backed by `UserDefaults.standard` and `NotificationCenter.default`.
    public static let shared = BrowserInterfaceTypographyScale()

    @Published public private(set) var fontSizePreset: FontSizePreset
    @Published public private(set) var defaultFontSizePt: Int
    @Published public private(set) var minimumFontSizePt: Int
    @Published public private(set) var defaultFontFamily: DefaultFontFamily
    @Published public private(set) var defaultPageZoomPercent: Int

    private let preferencesStore: BrowserPreferencesStore
    private let notificationCenter: NotificationCenter
    private let observerBox: TypographyObserverBox

    /// Discrete UI scale multipliers mapped to Brave-aligned `FontSizePreset` values.
    nonisolated public static func uiScaleFactor(for preset: FontSizePreset) -> CGFloat {
        switch preset {
        case .verySmall:
            return 0.85
        case .small:
            return 0.92
        case .medium:
            return 1.0
        case .large:
            return 1.14
        case .veryLarge:
            return 1.28
        }
    }

    /// Maps `FontSizePreset` to SwiftUI's `DynamicTypeSize` for semantic font scaling.
    nonisolated public static func dynamicTypeSize(for preset: FontSizePreset) -> DynamicTypeSize {
        switch preset {
        case .verySmall:
            return .xSmall
        case .small:
            return .small
        case .medium:
            return .large
        case .large:
            return .xxLarge
        case .veryLarge:
            return .xxxLarge
        }
    }

    /// Active UI scale multiplier derived from `fontSizePreset`.
    public var uiScaleFactor: CGFloat {
        Self.uiScaleFactor(for: fontSizePreset)
    }

    /// Active SwiftUI `DynamicTypeSize` derived from `fontSizePreset`.
    public var dynamicTypeSize: DynamicTypeSize {
        Self.dynamicTypeSize(for: fontSizePreset)
    }

    /// Immutable metrics snapshot propagated via SwiftUI `EnvironmentValues`.
    public var metrics: PrismTypographyMetrics {
        PrismTypographyMetrics(
            fontSizePreset: fontSizePreset,
            defaultFontSizePt: defaultFontSizePt,
            minimumFontSizePt: minimumFontSizePt,
            defaultFontFamily: defaultFontFamily,
            defaultPageZoomPercent: defaultPageZoomPercent,
            uiScaleFactor: uiScaleFactor
        )
    }

    /// Environment default font override for SwiftUI containers; `nil` restores native macOS default.
    public var resolvedDefaultFont: Font? {
        guard fontSizePreset != .medium || defaultFontFamily != .system else {
            return nil
        }
        return font(size: 13, weight: .regular)
    }

    public init(
        preferencesStore: BrowserPreferencesStore = BrowserPreferencesStore(userDefaults: .standard),
        notificationCenter: NotificationCenter = .default
    ) {
        self.preferencesStore = preferencesStore
        self.notificationCenter = notificationCenter
        self.observerBox = TypographyObserverBox(center: notificationCenter)

        let loadedFontSizePt = Self.clampDefaultFontSizePt(preferencesStore.loadDefaultFontSizePt())
        let loadedPreset = preferencesStore.loadFontSizePreset()
        let loadedMinFontSizePt = Self.loadConfiguredMinimumFontSizePt(from: preferencesStore)
        let loadedFontFamily = preferencesStore.loadDefaultFontFamily()
        let loadedZoomPercent = TypographyAndZoomApplier.clampedZoomPercent(
            preferencesStore.loadDefaultPageZoomPercent()
        )

        self.fontSizePreset = loadedPreset
        self.defaultFontSizePt = loadedFontSizePt
        self.minimumFontSizePt = loadedMinFontSizePt
        self.defaultFontFamily = loadedFontFamily
        self.defaultPageZoomPercent = loadedZoomPercent

        registerObservers()
    }

    /// Scales a base UI font size according to the active `uiScaleFactor`.
    public func scaled(_ baseSize: CGFloat) -> CGFloat {
        guard baseSize > 0 else { return 0 }
        return baseSize * uiScaleFactor
    }

    /// Returns a scaled SwiftUI `Font` respecting both `uiScaleFactor` and `defaultFontFamily`.
    public func font(size baseSize: CGFloat, weight: Font.Weight = .regular) -> Font {
        metrics.font(size: baseSize, weight: weight)
    }

    /// Reloads all typography and zoom properties from `preferencesStore`.
    public func syncFromPreferences() {
        let loadedFontSizePt = Self.clampDefaultFontSizePt(preferencesStore.loadDefaultFontSizePt())
        let loadedPreset = preferencesStore.loadFontSizePreset()
        let loadedMinFontSizePt = Self.loadConfiguredMinimumFontSizePt(from: preferencesStore)
        let loadedFontFamily = preferencesStore.loadDefaultFontFamily()
        let loadedZoomPercent = TypographyAndZoomApplier.clampedZoomPercent(
            preferencesStore.loadDefaultPageZoomPercent()
        )

        apply(
            fontSizePreset: loadedPreset,
            defaultFontSizePt: loadedFontSizePt,
            minimumFontSizePt: loadedMinFontSizePt,
            defaultFontFamily: loadedFontFamily,
            defaultPageZoomPercent: loadedZoomPercent
        )
    }

    /// Applies explicit typography or zoom values in-place (useful for previews and deterministic tests).
    public func apply(
        fontSizePreset: FontSizePreset? = nil,
        defaultFontSizePt: Int? = nil,
        minimumFontSizePt: Int? = nil,
        defaultFontFamily: DefaultFontFamily? = nil,
        defaultPageZoomPercent: Int? = nil
    ) {
        if let preset = fontSizePreset, let pt = defaultFontSizePt {
            let clampedPt = Self.clampDefaultFontSizePt(pt)
            if self.fontSizePreset != preset {
                self.fontSizePreset = preset
            }
            if self.defaultFontSizePt != clampedPt {
                self.defaultFontSizePt = clampedPt
            }
        } else if let preset = fontSizePreset {
            if self.fontSizePreset != preset {
                self.fontSizePreset = preset
            }
            if self.defaultFontSizePt != preset.pointSize {
                self.defaultFontSizePt = preset.pointSize
            }
        } else if let pt = defaultFontSizePt {
            let clampedPt = Self.clampDefaultFontSizePt(pt)
            let nearest = FontSizePreset.nearest(forPointSize: clampedPt)
            if self.defaultFontSizePt != clampedPt {
                self.defaultFontSizePt = clampedPt
            }
            if self.fontSizePreset != nearest {
                self.fontSizePreset = nearest
            }
        }

        if let minPt = minimumFontSizePt {
            let clampedMin = Self.clampMinimumFontSizePt(minPt)
            if self.minimumFontSizePt != clampedMin {
                self.minimumFontSizePt = clampedMin
            }
        }

        if let family = defaultFontFamily, self.defaultFontFamily != family {
            self.defaultFontFamily = family
        }

        if let zoom = defaultPageZoomPercent {
            let clampedZoom = TypographyAndZoomApplier.clampedZoomPercent(zoom)
            if self.defaultPageZoomPercent != clampedZoom {
                self.defaultPageZoomPercent = clampedZoom
            }
        }
    }

    // MARK: - Private Notification Wiring

    private func registerObservers() {
        let zoomToken = notificationCenter.addObserver(
            forName: BrowserPreferencesBroadcast.didChangeDefaultZoomNotification,
            object: nil,
            queue: nil
        ) { [weak self] notification in
            let zoomPercent = notification.userInfo?[BrowserPreferencesBroadcast.defaultPageZoomPercentUserInfoKey] as? Int
            let fontSizePt = notification.userInfo?[BrowserPreferencesBroadcast.defaultFontSizePtUserInfoKey] as? Int
            let presetRaw = notification.userInfo?[BrowserPreferencesBroadcast.fontSizePresetUserInfoKey] as? String
            let preset = presetRaw.flatMap(FontSizePreset.init(rawValue:))

            Self.dispatchToMain {
                self?.apply(
                    fontSizePreset: preset,
                    defaultFontSizePt: fontSizePt,
                    defaultPageZoomPercent: zoomPercent
                )
            }
        }
        observerBox.add(zoomToken)

        let contentToken = notificationCenter.addObserver(
            forName: BrowserPreferencesBroadcast.didChangeContentPreferencesNotification,
            object: nil,
            queue: nil
        ) { [weak self] notification in
            let familyRaw = notification.userInfo?[BrowserPreferencesBroadcast.defaultFontFamilyUserInfoKey] as? String
            guard let family = familyRaw.flatMap(DefaultFontFamily.init(rawValue:)) else {
                return
            }

            Self.dispatchToMain {
                self?.apply(defaultFontFamily: family)
            }
        }
        observerBox.add(contentToken)

        let accessibilityToken = notificationCenter.addObserver(
            forName: BrowserPreferencesBroadcast.didChangeAccessibilityPreferencesNotification,
            object: nil,
            queue: nil
        ) { [weak self] notification in
            guard let minFontSizePt = notification.userInfo?[BrowserPreferencesBroadcast.minimumFontSizePtUserInfoKey] as? Int else {
                return
            }

            Self.dispatchToMain {
                self?.apply(minimumFontSizePt: minFontSizePt)
            }
        }
        observerBox.add(accessibilityToken)
    }

    nonisolated fileprivate static func clampDefaultFontSizePt(_ pt: Int) -> Int {
        max(9, min(72, pt))
    }

    nonisolated fileprivate static func clampMinimumFontSizePt(_ pt: Int) -> Int {
        max(0, min(36, pt))
    }

    /// Reads an explicitly configured minimum font size from `UserDefaults`, returning `0`
    /// when the user has not explicitly customized minimum font size so default pages stay unmodified.
    nonisolated fileprivate static func loadConfiguredMinimumFontSizePt(from store: BrowserPreferencesStore) -> Int {
        guard let defaults = store.userDefaults,
              defaults.object(forKey: BrowserPreferencesStore.Keys.minimumFontSizePt) != nil
        else {
            return 0
        }
        return clampMinimumFontSizePt(defaults.integer(forKey: BrowserPreferencesStore.Keys.minimumFontSizePt))
    }

    nonisolated fileprivate static func dispatchToMain(_ action: @escaping @MainActor @Sendable () -> Void) {
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                action()
            }
        } else {
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    action()
                }
            }
        }
    }
}

// MARK: - SwiftUI Dynamic Typography ViewModifier

/// SwiftUI `ViewModifier` binding any native browser surface (`SettingsView`, `BraveNewTabView`,
/// History/Bookmarks/Downloads pages) to `BrowserInterfaceTypographyScale` for instant live rescaling.
@MainActor
public struct PrismDynamicTypographyModifier: ViewModifier {
    @ObservedObject private var typographyScale: BrowserInterfaceTypographyScale

    public init(scale: BrowserInterfaceTypographyScale = .shared) {
        self._typographyScale = ObservedObject(wrappedValue: scale)
    }

    public func body(content: Content) -> some View {
        content
            .environment(\.dynamicTypeSize, typographyScale.dynamicTypeSize)
            .environment(\.prismTypographyMetrics, typographyScale.metrics)
            .environment(\.font, typographyScale.resolvedDefaultFont)
    }
}

public extension View {
    /// Synchronizes this SwiftUI view hierarchy with Project Prism's live typography settings.
    @MainActor
    func prismDynamicTypography(
        _ scale: BrowserInterfaceTypographyScale = .shared
    ) -> some View {
        modifier(PrismDynamicTypographyModifier(scale: scale))
    }

    /// Convenience helper applying a scaled font derived from `BrowserInterfaceTypographyScale`.
    @MainActor
    func prismScaledFont(
        size: CGFloat,
        weight: Font.Weight = .regular,
        scale: BrowserInterfaceTypographyScale = .shared
    ) -> some View {
        font(scale.font(size: size, weight: weight))
    }
}

// MARK: - Live Webpage & CEF Typography/Zoom Applier

/// `@MainActor` applier translating typography and zoom preferences into:
/// 1. CEF runtime font preferences (`onApplyCefFontPreferences`),
/// 2. Safe, reversible webpage CSS overrides (`onInjectCSSAcrossLiveTabs`), and
/// 3. Live tab zoom updates (`onApplyZoomPercentAcrossLiveTabs`).
@MainActor
public final class TypographyAndZoomApplier {
    nonisolated public static let injectedStyleElementID = "prism-typography-override-style"
    nonisolated public static let defaultBaseFontSizePt: Int = BrowserPreferencesStore.defaultFontSizePt
    nonisolated public static let minZoomPercent: Int = 25
    nonisolated public static let maxZoomPercent: Int = 500

    public let typographyScale: BrowserInterfaceTypographyScale

    public private(set) var fontSizePreset: FontSizePreset
    public private(set) var defaultFontSizePt: Int
    public private(set) var minimumFontSizePt: Int
    public private(set) var defaultFontFamily: DefaultFontFamily
    public private(set) var defaultPageZoomPercent: Int
    public private(set) var lastAppliedWebpageCSS: String = ""

    /// Invoked whenever default font size, minimum font size, or font family changes.
    public var onApplyCefFontPreferences: ((Int, Int, DefaultFontFamily) -> Void)?
    /// Invoked with generated webpage CSS (or `""` to cleanly remove the override style element).
    public var onInjectCSSAcrossLiveTabs: ((String) -> Void)?
    /// Invoked with clamped page zoom percentage (`25...500`) whenever default zoom changes.
    public var onApplyZoomPercentAcrossLiveTabs: ((Int) -> Void)?

    private let preferencesStore: BrowserPreferencesStore
    private let notificationCenter: NotificationCenter
    private let observerBox: TypographyObserverBox

    public init(
        preferencesStore: BrowserPreferencesStore = BrowserPreferencesStore(userDefaults: .standard),
        notificationCenter: NotificationCenter = .default,
        typographyScale: BrowserInterfaceTypographyScale? = nil,
        onApplyCefFontPreferences: ((Int, Int, DefaultFontFamily) -> Void)? = nil,
        onInjectCSSAcrossLiveTabs: ((String) -> Void)? = nil,
        onApplyZoomPercentAcrossLiveTabs: ((Int) -> Void)? = nil
    ) {
        self.preferencesStore = preferencesStore
        self.notificationCenter = notificationCenter
        self.observerBox = TypographyObserverBox(center: notificationCenter)
        self.typographyScale = typographyScale ?? BrowserInterfaceTypographyScale(
            preferencesStore: preferencesStore,
            notificationCenter: notificationCenter
        )
        self.onApplyCefFontPreferences = onApplyCefFontPreferences
        self.onInjectCSSAcrossLiveTabs = onInjectCSSAcrossLiveTabs
        self.onApplyZoomPercentAcrossLiveTabs = onApplyZoomPercentAcrossLiveTabs

        self.fontSizePreset = preferencesStore.loadFontSizePreset()
        self.defaultFontSizePt = BrowserInterfaceTypographyScale.clampDefaultFontSizePt(
            preferencesStore.loadDefaultFontSizePt()
        )
        self.minimumFontSizePt = BrowserInterfaceTypographyScale.loadConfiguredMinimumFontSizePt(
            from: preferencesStore
        )
        self.defaultFontFamily = preferencesStore.loadDefaultFontFamily()
        self.defaultPageZoomPercent = Self.clampedZoomPercent(
            preferencesStore.loadDefaultPageZoomPercent()
        )
        self.lastAppliedWebpageCSS = Self.buildWebpageTypographyCSS(
            preset: fontSizePreset,
            defaultFontSizePt: defaultFontSizePt,
            minimumFontSizePt: minimumFontSizePt,
            fontFamily: defaultFontFamily
        )

        registerObservers()
    }

    // MARK: - Pure Static Helpers

    /// Clamps a zoom percentage to Chromium/CEF's supported `[25, 500]` range.
    nonisolated public static func clampedZoomPercent(_ percent: Int) -> Int {
        max(minZoomPercent, min(maxZoomPercent, percent))
    }

    /// Converts a percentage (`25...500`) to Chromium/CEF zoom level: `log(clamped / 100.0) / log(1.2)`.
    nonisolated public static func cefZoomLevel(forPercent percent: Int) -> Double {
        let clamped = clampedZoomPercent(percent)
        if clamped == 100 {
            return 0.0
        }
        return log(Double(clamped) / 100.0) / log(1.2)
    }

    /// Maps `DefaultFontFamily` to a safe CSS `font-family` stack, or `nil` for `.system`.
    nonisolated public static func cssFontFamilyStack(for family: DefaultFontFamily) -> String? {
        switch family {
        case .system:
            return nil
        case .pingFangTC:
            return "\"PingFang TC\", \"Noto Sans TC\", \"Microsoft JhengHei\", -apple-system, BlinkMacSystemFont, sans-serif"
        case .helveticaNeue:
            return "\"Helvetica Neue\", Helvetica, Arial, -apple-system, BlinkMacSystemFont, sans-serif"
        case .georgia:
            return "Georgia, \"Noto Serif TC\", \"Songti TC\", serif"
        case .timesNewRoman:
            return "\"Times New Roman\", Times, \"Songti TC\", serif"
        case .sfMono:
            return "\"SF Mono\", Menlo, Monaco, Consolas, ui-monospace, monospace"
        }
    }

    /// Builds safe, reversible webpage override CSS targeting `html, body` and readable text
    /// elements while explicitly excluding icon fonts (`.fa`, `.material-icons`, `[class*="icon"]`, etc.).
    ///
    /// Returns an empty string `""` when preferences are back at defaults
    /// (`.medium` / `16pt` + `minimumFontSizePt == 0` + `.system`) so callers cleanly remove the injected style.
    nonisolated public static func buildWebpageTypographyCSS(
        preset: FontSizePreset,
        defaultFontSizePt: Int,
        minimumFontSizePt: Int,
        fontFamily: DefaultFontFamily
    ) -> String {
        let clampedPt = BrowserInterfaceTypographyScale.clampDefaultFontSizePt(defaultFontSizePt)
        let resolvedPt = (clampedPt == defaultBaseFontSizePt && preset != .medium)
            ? preset.pointSize
            : clampedPt
        let clampedMinPt = BrowserInterfaceTypographyScale.clampMinimumFontSizePt(minimumFontSizePt)

        let hasFontSizeOverride = resolvedPt != defaultBaseFontSizePt
        let hasMinimumFontOverride = clampedMinPt > 0
        let fontStack = cssFontFamilyStack(for: fontFamily)
        let hasFontFamilyOverride = fontStack != nil

        guard hasFontSizeOverride || hasMinimumFontOverride || hasFontFamilyOverride else {
            return ""
        }

        let iconExclusions =
            ":not(.fa):not(.fas):not(.far):not(.fab):not(.fal):not(.fad)"
            + ":not(.material-icons):not(.material-symbols-outlined):not(.material-symbols-rounded):not(.material-symbols-sharp)"
            + ":not([class*=\"icon\"]):not([class*=\"Icon\"]):not([class*=\"fa-\"]):not([class*=\"bi-\"]):not([data-icon])"

        var rules: [String] = ["/* Prism Typography Override */"]

        if hasFontSizeOverride {
            let percent = Double(resolvedPt) / Double(defaultBaseFontSizePt) * 100.0
            let formattedPercent = formatCSSPercentage(percent)
            rules.append(
                "html { font-size: \(formattedPercent)% !important; }"
            )
            if hasMinimumFontOverride {
                rules.append(
                    "body { font-size: max(1rem, \(clampedMinPt)px) !important; }"
                )
                rules.append(
                    "body :is(p, li, article, blockquote, dd, dt, td, th, figcaption, label)\(iconExclusions) { font-size: max(1rem, \(clampedMinPt)px) !important; }"
                )
            } else {
                rules.append(
                    "body { font-size: 1rem !important; }"
                )
                rules.append(
                    "body :is(p, li, article, blockquote, dd, dt, td, th, figcaption, label)\(iconExclusions) { font-size: 1rem !important; }"
                )
            }
        } else if hasMinimumFontOverride {
            rules.append(
                "html, body { font-size: max(1em, \(clampedMinPt)px) !important; }"
            )
            rules.append(
                "body :is(p, li, article, blockquote, dd, dt, td, th, figcaption, label)\(iconExclusions) { font-size: max(1em, \(clampedMinPt)px) !important; }"
            )
        }

        if let fontStack {
            rules.append(
                "html, body { font-family: \(fontStack) !important; }"
            )
            if fontFamily == .sfMono {
                rules.append(
                    "body :is(p, li, article, section, main, blockquote, dd, dt, td, th, figcaption, label, a, span, div, h1, h2, h3, h4, h5, h6, input, textarea, button, select, code, pre, kbd, samp)\(iconExclusions) { font-family: \(fontStack) !important; }"
                )
            } else {
                rules.append(
                    "body :is(p, li, article, section, main, blockquote, dd, dt, td, th, figcaption, label, a, span, div, h1, h2, h3, h4, h5, h6, input, textarea, button, select)\(iconExclusions):not(code):not(pre):not(kbd):not(samp) { font-family: \(fontStack) !important; }"
                )
            }
        }

        return rules.joined(separator: "\n")
    }

    /// Generates an idempotent JavaScript snippet that either upserts the `<style>` element
    /// (`injectedStyleElementID`) or cleanly removes it when `css` is empty.
    nonisolated public static func buildStyleInjectionJavaScript(css: String) -> String {
        let id = injectedStyleElementID
        if css.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return "(function(){var el=document.getElementById(\"\(id)\");if(el&&el.parentNode){el.parentNode.removeChild(el);}})();"
        }

        let encodedCSS: String
        if let jsonData = try? JSONSerialization.data(withJSONObject: [css], options: []),
           let jsonArray = String(data: jsonData, encoding: .utf8),
           jsonArray.count >= 2
        {
            encodedCSS = String(jsonArray.dropFirst().dropLast())
        } else {
            let escaped = css
                .replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "\"", with: "\\\"")
                .replacingOccurrences(of: "\n", with: "\\n")
            encodedCSS = "\"\(escaped)\""
        }

        return "(function(){var id=\"\(id)\";var el=document.getElementById(id);if(!el){el=document.createElement(\"style\");el.id=id;(document.head||document.documentElement).appendChild(el);}el.textContent=\(encodedCSS);})();"
    }

    // MARK: - Imperative Application APIs

    /// Returns the webpage CSS corresponding to the applier's current typography state.
    public func currentWebpageTypographyCSS() -> String {
        Self.buildWebpageTypographyCSS(
            preset: fontSizePreset,
            defaultFontSizePt: defaultFontSizePt,
            minimumFontSizePt: minimumFontSizePt,
            fontFamily: defaultFontFamily
        )
    }

    /// Pushes all current typography and zoom preferences through the injected runtime closures.
    public func applyCurrentPreferences() {
        dispatchTypographyCallbacks()
        onApplyZoomPercentAcrossLiveTabs?(defaultPageZoomPercent)
    }

    /// Updates typography state and invokes CEF font preferences and live-tab CSS injection callbacks.
    public func applyTypography(
        preset: FontSizePreset? = nil,
        defaultFontSizePt: Int? = nil,
        minimumFontSizePt: Int? = nil,
        fontFamily: DefaultFontFamily? = nil
    ) {
        if let preset, let pt = defaultFontSizePt {
            self.fontSizePreset = preset
            self.defaultFontSizePt = BrowserInterfaceTypographyScale.clampDefaultFontSizePt(pt)
        } else if let preset {
            self.fontSizePreset = preset
            self.defaultFontSizePt = preset.pointSize
        } else if let pt = defaultFontSizePt {
            let clamped = BrowserInterfaceTypographyScale.clampDefaultFontSizePt(pt)
            self.defaultFontSizePt = clamped
            self.fontSizePreset = FontSizePreset.nearest(forPointSize: clamped)
        }

        if let minPt = minimumFontSizePt {
            self.minimumFontSizePt = BrowserInterfaceTypographyScale.clampMinimumFontSizePt(minPt)
        }

        if let fontFamily {
            self.defaultFontFamily = fontFamily
        }

        typographyScale.apply(
            fontSizePreset: self.fontSizePreset,
            defaultFontSizePt: self.defaultFontSizePt,
            minimumFontSizePt: self.minimumFontSizePt,
            defaultFontFamily: self.defaultFontFamily
        )
        dispatchTypographyCallbacks()
    }

    /// Updates default page zoom percentage (clamped to `25...500`) and invokes the live-tab zoom callback.
    public func applyZoomPercent(_ percent: Int) {
        let clamped = Self.clampedZoomPercent(percent)
        self.defaultPageZoomPercent = clamped
        typographyScale.apply(defaultPageZoomPercent: clamped)
        onApplyZoomPercentAcrossLiveTabs?(clamped)
    }

    // MARK: - Private Implementation

    private func registerObservers() {
        let zoomToken = notificationCenter.addObserver(
            forName: BrowserPreferencesBroadcast.didChangeDefaultZoomNotification,
            object: nil,
            queue: nil
        ) { [weak self] notification in
            let zoomPercent = notification.userInfo?[BrowserPreferencesBroadcast.defaultPageZoomPercentUserInfoKey] as? Int
            let fontSizePt = notification.userInfo?[BrowserPreferencesBroadcast.defaultFontSizePtUserInfoKey] as? Int
            let presetRaw = notification.userInfo?[BrowserPreferencesBroadcast.fontSizePresetUserInfoKey] as? String
            let preset = presetRaw.flatMap(FontSizePreset.init(rawValue:))

            BrowserInterfaceTypographyScale.dispatchToMain {
                self?.handleDefaultZoomNotification(
                    zoomPercent: zoomPercent,
                    fontSizePt: fontSizePt,
                    preset: preset
                )
            }
        }
        observerBox.add(zoomToken)

        let contentToken = notificationCenter.addObserver(
            forName: BrowserPreferencesBroadcast.didChangeContentPreferencesNotification,
            object: nil,
            queue: nil
        ) { [weak self] notification in
            let familyRaw = notification.userInfo?[BrowserPreferencesBroadcast.defaultFontFamilyUserInfoKey] as? String
            guard let family = familyRaw.flatMap(DefaultFontFamily.init(rawValue:)) else {
                return
            }

            BrowserInterfaceTypographyScale.dispatchToMain {
                self?.handleContentFontFamilyNotification(family)
            }
        }
        observerBox.add(contentToken)

        let accessibilityToken = notificationCenter.addObserver(
            forName: BrowserPreferencesBroadcast.didChangeAccessibilityPreferencesNotification,
            object: nil,
            queue: nil
        ) { [weak self] notification in
            guard let minFontSizePt = notification.userInfo?[BrowserPreferencesBroadcast.minimumFontSizePtUserInfoKey] as? Int else {
                return
            }

            BrowserInterfaceTypographyScale.dispatchToMain {
                self?.handleAccessibilityMinimumFontNotification(minFontSizePt)
            }
        }
        observerBox.add(accessibilityToken)
    }

    private func handleDefaultZoomNotification(
        zoomPercent: Int?,
        fontSizePt: Int?,
        preset: FontSizePreset?
    ) {
        let nextZoom = zoomPercent.map(Self.clampedZoomPercent)
        let zoomChanged = nextZoom != nil && nextZoom != defaultPageZoomPercent

        let nextPt: Int? = fontSizePt.map(BrowserInterfaceTypographyScale.clampDefaultFontSizePt)
            ?? preset?.pointSize
        let nextPreset: FontSizePreset? = preset
            ?? nextPt.map(FontSizePreset.nearest(forPointSize:))

        let fontChanged = (nextPt != nil && nextPt != defaultFontSizePt)
            || (nextPreset != nil && nextPreset != fontSizePreset)

        if let nextZoom, zoomChanged || !fontChanged {
            defaultPageZoomPercent = nextZoom
            typographyScale.apply(defaultPageZoomPercent: nextZoom)
            onApplyZoomPercentAcrossLiveTabs?(nextZoom)
        }

        if fontChanged {
            if let nextPreset {
                fontSizePreset = nextPreset
            }
            if let nextPt {
                defaultFontSizePt = nextPt
            }
            typographyScale.apply(
                fontSizePreset: fontSizePreset,
                defaultFontSizePt: defaultFontSizePt
            )
            dispatchTypographyCallbacks()
        }
    }

    private func handleContentFontFamilyNotification(_ family: DefaultFontFamily) {
        guard family != defaultFontFamily else {
            return
        }
        defaultFontFamily = family
        typographyScale.apply(defaultFontFamily: family)
        dispatchTypographyCallbacks()
    }

    private func handleAccessibilityMinimumFontNotification(_ minFontSizePt: Int) {
        let clamped = BrowserInterfaceTypographyScale.clampMinimumFontSizePt(minFontSizePt)
        guard clamped != minimumFontSizePt else {
            return
        }
        minimumFontSizePt = clamped
        typographyScale.apply(minimumFontSizePt: clamped)
        dispatchTypographyCallbacks()
    }

    private func dispatchTypographyCallbacks() {
        let css = currentWebpageTypographyCSS()
        lastAppliedWebpageCSS = css
        onApplyCefFontPreferences?(defaultFontSizePt, minimumFontSizePt, defaultFontFamily)
        onInjectCSSAcrossLiveTabs?(css)
    }

    nonisolated private static func formatCSSPercentage(_ value: Double) -> String {
        let rounded = (value * 100).rounded() / 100
        if rounded.truncatingRemainder(dividingBy: 1) == 0 {
            return String(Int(rounded))
        }
        if (rounded * 10).truncatingRemainder(dividingBy: 1) == 0 {
            return String(format: "%.1f", rounded)
        }
        return String(format: "%.2f", rounded)
    }
}
