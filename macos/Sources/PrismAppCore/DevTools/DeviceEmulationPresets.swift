import CoreGraphics
import Foundation

// MARK: - Device Emulation Preset

/// Standard mobile/tablet/responsive device profile for DevTools Device Emulation Mode.
public struct DeviceEmulationPreset: Identifiable, Sendable, Equatable, Hashable {
    public let id: String
    public let name: String
    public let width: Int
    public let height: Int
    public let deviceScaleFactor: Double
    public let isMobile: Bool
    public let hasTouch: Bool
    public let userAgent: String

    public init(
        id: String,
        name: String,
        width: Int,
        height: Int,
        deviceScaleFactor: Double,
        isMobile: Bool,
        hasTouch: Bool,
        userAgent: String
    ) {
        self.id = id
        self.name = name
        self.width = width
        self.height = height
        self.deviceScaleFactor = deviceScaleFactor
        self.isMobile = isMobile
        self.hasTouch = hasTouch
        self.userAgent = userAgent
    }

    public var isResponsive: Bool {
        id == Self.responsive.id
    }

    // MARK: Built-in Standard Presets

    public static let responsive = DeviceEmulationPreset(
        id: "responsive",
        name: "Responsive",
        width: 400,
        height: 700,
        deviceScaleFactor: 1.0,
        isMobile: true,
        hasTouch: true,
        userAgent: ""
    )

    public static let iPhoneSE = DeviceEmulationPreset(
        id: "iphone-se",
        name: "iPhone SE",
        width: 375,
        height: 667,
        deviceScaleFactor: 2.0,
        isMobile: true,
        hasTouch: true,
        userAgent: "Mozilla/5.0 (iPhone; CPU iPhone OS 17_5 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.5 Mobile/15E148 Safari/604.1"
    )

    public static let iPhone14Pro = DeviceEmulationPreset(
        id: "iphone-14-pro",
        name: "iPhone 14 Pro",
        width: 393,
        height: 852,
        deviceScaleFactor: 3.0,
        isMobile: true,
        hasTouch: true,
        userAgent: "Mozilla/5.0 (iPhone; CPU iPhone OS 17_5 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.5 Mobile/15E148 Safari/604.1"
    )

    public static let iPhone16ProMax = DeviceEmulationPreset(
        id: "iphone-16-pro-max",
        name: "iPhone 16 Pro Max",
        width: 440,
        height: 956,
        deviceScaleFactor: 3.0,
        isMobile: true,
        hasTouch: true,
        userAgent: "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1"
    )

    public static let pixel7 = DeviceEmulationPreset(
        id: "pixel-7",
        name: "Pixel 7",
        width: 412,
        height: 915,
        deviceScaleFactor: 2.625,
        isMobile: true,
        hasTouch: true,
        userAgent: "Mozilla/5.0 (Linux; Android 14; Pixel 7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Mobile Safari/537.36"
    )

    public static let iPadMini = DeviceEmulationPreset(
        id: "ipad-mini",
        name: "iPad Mini",
        width: 768,
        height: 1024,
        deviceScaleFactor: 2.0,
        isMobile: true,
        hasTouch: true,
        userAgent: "Mozilla/5.0 (iPad; CPU OS 17_5 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.5 Mobile/15E148 Safari/604.1"
    )

    public static let iPadAir = DeviceEmulationPreset(
        id: "ipad-air",
        name: "iPad Air",
        width: 820,
        height: 1180,
        deviceScaleFactor: 2.0,
        isMobile: true,
        hasTouch: true,
        userAgent: "Mozilla/5.0 (iPad; CPU OS 17_5 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.5 Mobile/15E148 Safari/604.1"
    )

    /// Ordered preset catalog matching the Device Toolbar dropdown.
    public static let allPresets: [DeviceEmulationPreset] = [
        .responsive,
        .iPhoneSE,
        .iPhone14Pro,
        .iPhone16ProMax,
        .pixel7,
        .iPadMini,
        .iPadAir,
    ]

    /// Fixed hardware device presets (excluding `Responsive`).
    public static let hardwarePresets: [DeviceEmulationPreset] = [
        .iPhoneSE,
        .iPhone14Pro,
        .iPhone16ProMax,
        .pixel7,
        .iPadMini,
        .iPadAir,
    ]

    public static func preset(id: String) -> DeviceEmulationPreset? {
        allPresets.first { $0.id == id }
    }
}

// MARK: - Device Zoom Option

/// Viewport scaling mode for the responsive device preview canvas.
public enum DeviceZoomOption: Sendable, Equatable, Hashable, CaseIterable {
    case fitToWindow
    case p50
    case p75
    case p100
    case p125

    public var displayTitle: String {
        switch self {
        case .fitToWindow: return "Fit to window"
        case .p50: return "50%"
        case .p75: return "75%"
        case .p100: return "100%"
        case .p125: return "125%"
        }
    }

    /// Fixed scale multiplier, or `nil` when auto-fitting to the available viewport bounds.
    public var fixedScale: CGFloat? {
        switch self {
        case .fitToWindow: return nil
        case .p50: return 0.50
        case .p75: return 0.75
        case .p100: return 1.00
        case .p125: return 1.25
        }
    }

    /// Compact toolbar label reflecting either the explicit zoom or the live computed fit scale.
    public func toolbarTitle(effectiveScale: CGFloat? = nil) -> String {
        switch self {
        case .fitToWindow:
            if let effectiveScale, effectiveScale.isFinite, effectiveScale > 0 {
                let percent = Int((effectiveScale * 100.0).rounded())
                return "\(percent)%"
            }
            return "Fit"
        case .p50, .p75, .p100, .p125:
            return displayTitle
        }
    }
}

// MARK: - Network Throttling Preset

/// Chromium DevTools network throttling profiles mapped to `Network.emulateNetworkConditions`.
public enum NetworkThrottlingPreset: String, Sendable, Equatable, Hashable, CaseIterable {
    case none
    case fast4G
    case slow4G
    case regular3G
    case offline

    public var displayTitle: String {
        switch self {
        case .none: return "No throttling"
        case .fast4G: return "Fast 4G"
        case .slow4G: return "Slow 4G"
        case .regular3G: return "3G"
        case .offline: return "Offline"
        }
    }

    /// Whether network connectivity is simulated as completely offline.
    public var isOffline: Bool {
        self == .offline
    }

    /// Simulated minimum round-trip latency in milliseconds (`Network.emulateNetworkConditions.latency`).
    public var latencyMs: Double {
        switch self {
        case .none: return 0
        case .fast4G: return 60
        case .slow4G: return 150
        case .regular3G: return 400
        case .offline: return 0
        }
    }

    /// Simulated maximum download throughput in bytes/sec (`-1` disables throttling, `0` blocks all traffic).
    public var downloadThroughputBytesPerSec: Double {
        switch self {
        case .none: return -1
        case .fast4G: return 1_179_648 // ~9 Mbps (Chromium DevTools Fast 4G)
        case .slow4G: return 204_800   // ~1.6 Mbps (Chromium DevTools Slow 4G)
        case .regular3G: return 64_000 // ~500 Kbps (Chromium DevTools 3G)
        case .offline: return 0
        }
    }

    /// Simulated maximum upload throughput in bytes/sec (`-1` disables throttling, `0` blocks all traffic).
    public var uploadThroughputBytesPerSec: Double {
        switch self {
        case .none: return -1
        case .fast4G: return 196_608   // ~1.5 Mbps
        case .slow4G: return 96_000    // ~750 Kbps
        case .regular3G: return 64_000 // ~500 Kbps
        case .offline: return 0
        }
    }

    /// Standard Chromium CDP `Network.ConnectionType` string.
    public var cdpConnectionType: String {
        switch self {
        case .none: return "none"
        case .fast4G: return "cellular4g"
        case .slow4G: return "cellular4g"
        case .regular3G: return "cellular3g"
        case .offline: return "none"
        }
    }
}

// MARK: - Device Emulation State

/// Complete immutable snapshot of active DevTools Device Emulation settings.
public struct DeviceEmulationState: Sendable, Equatable, Hashable {
    public static let minDimension: Int = 240
    public static let maxDimension: Int = 3840

    public var isEnabled: Bool
    public var preset: DeviceEmulationPreset
    public var width: Int
    public var height: Int
    public var deviceScaleFactor: Double
    public var isMobile: Bool
    public var hasTouch: Bool
    public var userAgent: String
    public var zoom: DeviceZoomOption
    public var networkThrottling: NetworkThrottlingPreset
    public var isLandscape: Bool

    public init(
        isEnabled: Bool = true,
        preset: DeviceEmulationPreset = .iPhoneSE,
        width: Int? = nil,
        height: Int? = nil,
        deviceScaleFactor: Double? = nil,
        isMobile: Bool? = nil,
        hasTouch: Bool? = nil,
        userAgent: String? = nil,
        zoom: DeviceZoomOption = .fitToWindow,
        networkThrottling: NetworkThrottlingPreset = .none,
        isLandscape: Bool = false
    ) {
        self.isEnabled = isEnabled
        self.preset = preset
        let resolvedWidth = width ?? (isLandscape ? preset.height : preset.width)
        let resolvedHeight = height ?? (isLandscape ? preset.width : preset.height)
        self.width = Self.clampDimension(resolvedWidth)
        self.height = Self.clampDimension(resolvedHeight)
        self.deviceScaleFactor = max(0.5, deviceScaleFactor ?? preset.deviceScaleFactor)
        self.isMobile = isMobile ?? preset.isMobile
        self.hasTouch = hasTouch ?? preset.hasTouch
        self.userAgent = userAgent ?? preset.userAgent
        self.zoom = zoom
        self.networkThrottling = networkThrottling
        self.isLandscape = isLandscape
    }

    /// Default device toolbar state matching iPhone SE (375 × 667), Fit to window, No throttling.
    public static var defaultState: DeviceEmulationState {
        DeviceEmulationState(
            isEnabled: true,
            preset: .iPhoneSE,
            zoom: .fitToWindow,
            networkThrottling: .none,
            isLandscape: false
        )
    }

    /// Clamps a viewport dimension strictly into `240...3840`.
    public static func clampDimension(_ value: Int) -> Int {
        min(max(value, minDimension), maxDimension)
    }

    /// Applies a selected preset; choosing `Responsive` keeps the current clamped dimensions.
    public mutating func applyPreset(_ newPreset: DeviceEmulationPreset) {
        preset = newPreset
        if newPreset.isResponsive {
            width = Self.clampDimension(width)
            height = Self.clampDimension(height)
            deviceScaleFactor = newPreset.deviceScaleFactor
            isMobile = newPreset.isMobile
            hasTouch = newPreset.hasTouch
            userAgent = newPreset.userAgent
            isLandscape = width > height
        } else {
            width = Self.clampDimension(newPreset.width)
            height = Self.clampDimension(newPreset.height)
            deviceScaleFactor = newPreset.deviceScaleFactor
            isMobile = newPreset.isMobile
            hasTouch = newPreset.hasTouch
            userAgent = newPreset.userAgent
            isLandscape = width > height
        }
    }

    /// Sets custom user-edited dimensions (clamped to `240...3840`).
    /// Switches preset to `Responsive` when dimensions diverge from the currently selected hardware preset.
    public mutating func setCustomDimensions(width newWidth: Int, height newHeight: Int) {
        let clampedWidth = Self.clampDimension(newWidth)
        let clampedHeight = Self.clampDimension(newHeight)
        self.width = clampedWidth
        self.height = clampedHeight
        self.isLandscape = clampedWidth > clampedHeight

        if !preset.isResponsive {
            let matchesPortrait = (clampedWidth == preset.width && clampedHeight == preset.height)
            let matchesLandscape = (clampedWidth == preset.height && clampedHeight == preset.width)
            if !matchesPortrait && !matchesLandscape {
                preset = .responsive
                deviceScaleFactor = DeviceEmulationPreset.responsive.deviceScaleFactor
                isMobile = DeviceEmulationPreset.responsive.isMobile
                hasTouch = DeviceEmulationPreset.responsive.hasTouch
                userAgent = DeviceEmulationPreset.responsive.userAgent
            }
        }
    }

    /// Swaps viewport width and height and toggles portrait/landscape orientation.
    public mutating func toggleOrientation() {
        let previousWidth = width
        width = Self.clampDimension(height)
        height = Self.clampDimension(previousWidth)
        isLandscape.toggle()
    }
}

// MARK: - CDP Command Descriptor & Builder

/// Single Chromium DevTools Protocol command pair ready for `prism_cef_host_dispatch_cdp`.
public struct DeviceEmulationCDPCommand: Sendable, Equatable, Hashable {
    public let method: String
    public let paramsJSON: String

    public init(method: String, paramsJSON: String) {
        self.method = method
        self.paramsJSON = paramsJSON
    }
}

/// Builds standard Chromium CDP JSON payloads and viewport layout geometry for Device Emulation Mode.
public struct DeviceEmulationCDPCommandBuilder: Sendable {
    public static let defaultCanvasPadding: CGFloat = 20

    public init() {}

    // MARK: Individual CDP Commands

    /// Builds `Emulation.setDeviceMetricsOverride`.
    public static func setDeviceMetricsOverride(
        width: Int,
        height: Int,
        deviceScaleFactor: Double,
        isMobile: Bool,
        isLandscape: Bool = false
    ) -> DeviceEmulationCDPCommand {
        let clampedWidth = DeviceEmulationState.clampDimension(width)
        let clampedHeight = DeviceEmulationState.clampDimension(height)
        let safeScale = max(0.5, deviceScaleFactor.isFinite ? deviceScaleFactor : 1.0)
        let orientationType = isLandscape ? "landscapePrimary" : "portraitPrimary"
        let orientationAngle = isLandscape ? 90 : 0

        let payload: [String: Any] = [
            "width": clampedWidth,
            "height": clampedHeight,
            "deviceScaleFactor": safeScale,
            "mobile": isMobile,
            "screenWidth": clampedWidth,
            "screenHeight": clampedHeight,
            "positionX": 0,
            "positionY": 0,
            "screenOrientation": [
                "type": orientationType,
                "angle": orientationAngle,
            ],
        ]
        return DeviceEmulationCDPCommand(
            method: "Emulation.setDeviceMetricsOverride",
            paramsJSON: encodeJSONObject(payload)
        )
    }

    /// Builds `Emulation.clearDeviceMetricsOverride`.
    public static func clearDeviceMetricsOverride() -> DeviceEmulationCDPCommand {
        DeviceEmulationCDPCommand(
            method: "Emulation.clearDeviceMetricsOverride",
            paramsJSON: "{}"
        )
    }

    /// Builds `Emulation.setUserAgentOverride`.
    public static func setUserAgentOverride(
        userAgent: String,
        platform: String? = nil
    ) -> DeviceEmulationCDPCommand {
        var payload: [String: Any] = [
            "userAgent": userAgent,
        ]
        if let platform, !platform.isEmpty {
            payload["platform"] = platform
        }
        return DeviceEmulationCDPCommand(
            method: "Emulation.setUserAgentOverride",
            paramsJSON: encodeJSONObject(payload)
        )
    }

    /// Builds `Emulation.setTouchEmulationEnabled`.
    public static func setTouchEmulationEnabled(
        _ enabled: Bool,
        maxTouchPoints: Int = 5
    ) -> DeviceEmulationCDPCommand {
        let payload: [String: Any] = [
            "enabled": enabled,
            "maxTouchPoints": enabled ? max(1, maxTouchPoints) : 0,
        ]
        return DeviceEmulationCDPCommand(
            method: "Emulation.setTouchEmulationEnabled",
            paramsJSON: encodeJSONObject(payload)
        )
    }

    /// Builds `Network.emulateNetworkConditions`.
    public static func emulateNetworkConditions(
        _ preset: NetworkThrottlingPreset
    ) -> DeviceEmulationCDPCommand {
        let payload: [String: Any] = [
            "offline": preset.isOffline,
            "latency": preset.latencyMs,
            "downloadThroughput": preset.downloadThroughputBytesPerSec,
            "uploadThroughput": preset.uploadThroughputBytesPerSec,
            "connectionType": preset.cdpConnectionType,
        ]
        return DeviceEmulationCDPCommand(
            method: "Network.emulateNetworkConditions",
            paramsJSON: encodeJSONObject(payload)
        )
    }

    // MARK: Complete State Sync & Reset Command Sequences

    /// Returns the ordered sequence of CDP commands needed to apply `state` (or reset if disabled).
    public static func commands(for state: DeviceEmulationState) -> [DeviceEmulationCDPCommand] {
        guard state.isEnabled else {
            return disableCommands()
        }
        return [
            setDeviceMetricsOverride(
                width: state.width,
                height: state.height,
                deviceScaleFactor: state.deviceScaleFactor,
                isMobile: state.isMobile,
                isLandscape: state.isLandscape
            ),
            setUserAgentOverride(
                userAgent: state.userAgent,
                platform: inferredPlatform(for: state.userAgent)
            ),
            setTouchEmulationEnabled(
                state.hasTouch,
                maxTouchPoints: state.hasTouch ? 5 : 0
            ),
            emulateNetworkConditions(state.networkThrottling),
        ]
    }

    /// Returns the ordered cleanup CDP commands dispatched when exiting Device Emulation Mode.
    public static func disableCommands() -> [DeviceEmulationCDPCommand] {
        [
            clearDeviceMetricsOverride(),
            setUserAgentOverride(userAgent: ""),
            setTouchEmulationEnabled(false, maxTouchPoints: 0),
            emulateNetworkConditions(.none),
        ]
    }

    // MARK: Centered Device Viewport Geometry

    /// Computes the centered preview viewport frame and effective scale inside `availableBounds`.
    ///
    /// - For `.fitToWindow`, scales down proportionally (never upscaling above `1.0`) so the
    ///   emulated viewport fits inside `availableBounds` with breathing room on the dark canvas.
    /// - For fixed zoom options (`.p50`, `.p75`, `.p100`, `.p125`), applies the exact zoom ratio
    ///   and centers the resulting frame inside `availableBounds`.
    public static func computeViewportFrame(
        in availableBounds: CGRect,
        viewportWidth: CGFloat,
        viewportHeight: CGFloat,
        zoom: DeviceZoomOption
    ) -> (frame: CGRect, effectiveScale: CGFloat) {
        computeViewportFrame(
            in: availableBounds,
            viewportWidth: viewportWidth,
            viewportHeight: viewportHeight,
            zoom: zoom,
            canvasPadding: defaultCanvasPadding
        )
    }

    /// Computes the centered preview viewport frame with configurable canvas padding.
    public static func computeViewportFrame(
        in availableBounds: CGRect,
        viewportWidth: CGFloat,
        viewportHeight: CGFloat,
        zoom: DeviceZoomOption,
        canvasPadding: CGFloat
    ) -> (frame: CGRect, effectiveScale: CGFloat) {
        guard availableBounds.width > 0,
              availableBounds.height > 0,
              viewportWidth > 0,
              viewportHeight > 0,
              availableBounds.width.isFinite,
              availableBounds.height.isFinite,
              viewportWidth.isFinite,
              viewportHeight.isFinite
        else {
            return (frame: .zero, effectiveScale: 1.0)
        }

        let effectiveScale: CGFloat
        if let fixed = zoom.fixedScale {
            effectiveScale = fixed
        } else {
            let safePadding = max(0, canvasPadding.isFinite ? canvasPadding : 0)
            let horizontalInset = min(safePadding, availableBounds.width * 0.1)
            let verticalInset = min(safePadding, availableBounds.height * 0.1)
            let usableWidth = max(1.0, availableBounds.width - horizontalInset * 2.0)
            let usableHeight = max(1.0, availableBounds.height - verticalInset * 2.0)
            let fitScale = min(usableWidth / viewportWidth, usableHeight / viewportHeight, 1.0)
            effectiveScale = max(0.1, fitScale)
        }

        let scaledWidth = viewportWidth * effectiveScale
        let scaledHeight = viewportHeight * effectiveScale
        let originX = availableBounds.minX + (availableBounds.width - scaledWidth) * 0.5
        let originY = availableBounds.minY + (availableBounds.height - scaledHeight) * 0.5

        let frame = CGRect(
            x: originX,
            y: originY,
            width: scaledWidth,
            height: scaledHeight
        )
        return (frame: frame, effectiveScale: effectiveScale)
    }

    // MARK: Internal Helpers

    private static func inferredPlatform(for userAgent: String) -> String? {
        guard !userAgent.isEmpty else { return nil }
        if userAgent.contains("iPhone") { return "iPhone" }
        if userAgent.contains("iPad") { return "iPad" }
        if userAgent.contains("Android") { return "Linux armv8l" }
        return nil
    }

    private static func encodeJSONObject(_ object: [String: Any]) -> String {
        guard JSONSerialization.isValidJSONObject(object),
              let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]),
              let string = String(data: data, encoding: .utf8)
        else {
            return "{}"
        }
        return string
    }
}
