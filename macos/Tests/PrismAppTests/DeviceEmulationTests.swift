import AppKit
import CoreGraphics
import Foundation
import PrismAppCore
import Testing

@Suite("DevTools Device Emulation Presets, CDP Builder, Geometry & Toolbar View", .serialized)
@MainActor
struct DeviceEmulationTests {

    // MARK: - Helpers

    private func decodeJSON(_ json: String) throws -> [String: Any] {
        let data = try #require(json.data(using: .utf8))
        let object = try JSONSerialization.jsonObject(with: data, options: [])
        return try #require(object as? [String: Any])
    }

    // MARK: - 1. Built-in Presets Verification

    @Test("Built-in preset catalog includes all 7 standard devices with exact dimensions, DPR, mobile/touch flags, and User-Agent")
    func builtInDevicePresetsCatalog() throws {
        let presets = DeviceEmulationPreset.allPresets
        #expect(presets.count == 7)
        #expect(presets.map(\.name) == [
            "Responsive",
            "iPhone SE",
            "iPhone 14 Pro",
            "iPhone 16 Pro Max",
            "Pixel 7",
            "iPad Mini",
            "iPad Air",
        ])

        // Unique IDs and Hashable/Equatable conformance
        #expect(Set(presets).count == 7)
        #expect(Set(presets.map(\.id)).count == 7)

        // Responsive
        #expect(DeviceEmulationPreset.responsive.isResponsive == true)
        #expect(DeviceEmulationPreset.responsive.userAgent.isEmpty)

        // iPhone SE (375 × 667, DPR 2, iOS Safari UA)
        let se = DeviceEmulationPreset.iPhoneSE
        #expect(se.width == 375)
        #expect(se.height == 667)
        #expect(se.deviceScaleFactor == 2.0)
        #expect(se.isMobile == true)
        #expect(se.hasTouch == true)
        #expect(se.userAgent.contains("iPhone"))
        #expect(se.userAgent.contains("Safari"))

        // iPhone 14 Pro (393 × 852, DPR 3)
        let iphone14 = DeviceEmulationPreset.iPhone14Pro
        #expect(iphone14.width == 393)
        #expect(iphone14.height == 852)
        #expect(iphone14.deviceScaleFactor == 3.0)
        #expect(iphone14.isMobile == true)
        #expect(iphone14.hasTouch == true)
        #expect(iphone14.userAgent.contains("iPhone"))

        // iPhone 16 Pro Max (440 × 956, DPR 3)
        let iphone16 = DeviceEmulationPreset.iPhone16ProMax
        #expect(iphone16.width == 440)
        #expect(iphone16.height == 956)
        #expect(iphone16.deviceScaleFactor == 3.0)
        #expect(iphone16.isMobile == true)
        #expect(iphone16.hasTouch == true)
        #expect(iphone16.userAgent.contains("iPhone"))

        // Pixel 7 (412 × 915, DPR 2.625)
        let pixel7 = DeviceEmulationPreset.pixel7
        #expect(pixel7.width == 412)
        #expect(pixel7.height == 915)
        #expect(pixel7.deviceScaleFactor == 2.625)
        #expect(pixel7.isMobile == true)
        #expect(pixel7.hasTouch == true)
        #expect(pixel7.userAgent.contains("Pixel 7"))
        #expect(pixel7.userAgent.contains("Android"))

        // iPad Mini (768 × 1024, DPR 2)
        let ipadMini = DeviceEmulationPreset.iPadMini
        #expect(ipadMini.width == 768)
        #expect(ipadMini.height == 1024)
        #expect(ipadMini.deviceScaleFactor == 2.0)
        #expect(ipadMini.isMobile == true)
        #expect(ipadMini.hasTouch == true)
        #expect(ipadMini.userAgent.contains("iPad"))

        // iPad Air (820 × 1180, DPR 2)
        let ipadAir = DeviceEmulationPreset.iPadAir
        #expect(ipadAir.width == 820)
        #expect(ipadAir.height == 1180)
        #expect(ipadAir.deviceScaleFactor == 2.0)
        #expect(ipadAir.isMobile == true)
        #expect(ipadAir.hasTouch == true)
        #expect(ipadAir.userAgent.contains("iPad"))

        // Lookup helper
        #expect(DeviceEmulationPreset.preset(id: "iphone-se") == .iPhoneSE)
        #expect(DeviceEmulationPreset.preset(id: "nonexistent") == nil)
    }

    // MARK: - 2. Orientation Rotation & Dimension Swapping

    @Test("Toggling orientation swaps width and height cleanly and updates CDP screenOrientation")
    func orientationSwapAndCDPPayload() throws {
        var state = DeviceEmulationState.defaultState
        #expect(state.preset == .iPhoneSE)
        #expect(state.width == 375)
        #expect(state.height == 667)
        #expect(state.isLandscape == false)

        // Portrait -> Landscape
        state.toggleOrientation()
        #expect(state.width == 667)
        #expect(state.height == 375)
        #expect(state.isLandscape == true)

        let landscapeCmd = DeviceEmulationCDPCommandBuilder.setDeviceMetricsOverride(
            width: state.width,
            height: state.height,
            deviceScaleFactor: state.deviceScaleFactor,
            isMobile: state.isMobile,
            isLandscape: state.isLandscape
        )
        #expect(landscapeCmd.method == "Emulation.setDeviceMetricsOverride")
        let landscapeJSON = try decodeJSON(landscapeCmd.paramsJSON)
        #expect(landscapeJSON["width"] as? Int == 667)
        #expect(landscapeJSON["height"] as? Int == 375)
        #expect(landscapeJSON["deviceScaleFactor"] as? Double == 2.0)
        #expect(landscapeJSON["mobile"] as? Bool == true)
        let landscapeOrientation = try #require(landscapeJSON["screenOrientation"] as? [String: Any])
        #expect(landscapeOrientation["type"] as? String == "landscapePrimary")
        #expect(landscapeOrientation["angle"] as? Int == 90)

        // Landscape -> Portrait restores exact original values
        state.toggleOrientation()
        #expect(state.width == 375)
        #expect(state.height == 667)
        #expect(state.isLandscape == false)

        let portraitCmd = DeviceEmulationCDPCommandBuilder.setDeviceMetricsOverride(
            width: state.width,
            height: state.height,
            deviceScaleFactor: state.deviceScaleFactor,
            isMobile: state.isMobile,
            isLandscape: state.isLandscape
        )
        let portraitJSON = try decodeJSON(portraitCmd.paramsJSON)
        let portraitOrientation = try #require(portraitJSON["screenOrientation"] as? [String: Any])
        #expect(portraitOrientation["type"] as? String == "portraitPrimary")
        #expect(portraitOrientation["angle"] as? Int == 0)
    }

    // MARK: - 3. Viewport Centering Geometry (Fit to Window & Fixed Zoom Ratios)

    @Test("computeViewportFrame centers iPhone SE accurately for Fit to window and all fixed zoom scales")
    func viewportCenteringGeometry() {
        let largeCanvas = CGRect(x: 0, y: 0, width: 800, height: 800)

        // Fit to window in spacious canvas caps scale at 1.0 and centers precisely
        let fitLarge = DeviceEmulationCDPCommandBuilder.computeViewportFrame(
            in: largeCanvas,
            viewportWidth: 375,
            viewportHeight: 667,
            zoom: .fitToWindow
        )
        #expect(fitLarge.effectiveScale == 1.0)
        #expect(fitLarge.frame.width == 375)
        #expect(fitLarge.frame.height == 667)
        #expect(abs(fitLarge.frame.midX - largeCanvas.midX) < 0.001)
        #expect(abs(fitLarge.frame.midY - largeCanvas.midY) < 0.001)

        // Fit to window in tight canvas shrinks proportionally and stays within bounds
        let tightCanvas = CGRect(x: 10, y: 20, width: 300, height: 400)
        let fitTight = DeviceEmulationCDPCommandBuilder.computeViewportFrame(
            in: tightCanvas,
            viewportWidth: 375,
            viewportHeight: 667,
            zoom: .fitToWindow
        )
        #expect(fitTight.effectiveScale < 1.0)
        #expect(fitTight.effectiveScale > 0.1)
        #expect(fitTight.frame.width <= tightCanvas.width)
        #expect(fitTight.frame.height <= tightCanvas.height)
        #expect(abs(fitTight.frame.midX - tightCanvas.midX) < 0.001)
        #expect(abs(fitTight.frame.midY - tightCanvas.midY) < 0.001)
        #expect(abs((fitTight.frame.width / fitTight.frame.height) - (375.0 / 667.0)) < 0.001)

        // Fixed zoom options: 50%, 75%, 100%, 125%
        let fixedCases: [(DeviceZoomOption, CGFloat)] = [
            (.p50, 0.50),
            (.p75, 0.75),
            (.p100, 1.00),
            (.p125, 1.25),
        ]
        for (option, expectedScale) in fixedCases {
            let result = DeviceEmulationCDPCommandBuilder.computeViewportFrame(
                in: largeCanvas,
                viewportWidth: 375,
                viewportHeight: 667,
                zoom: option
            )
            #expect(result.effectiveScale == expectedScale)
            #expect(abs(result.frame.width - 375.0 * expectedScale) < 0.001)
            #expect(abs(result.frame.height - 667.0 * expectedScale) < 0.001)
            #expect(abs(result.frame.midX - largeCanvas.midX) < 0.001)
            #expect(abs(result.frame.midY - largeCanvas.midY) < 0.001)
        }

        // Guard against degenerate bounds or viewport sizes (no NaN / Infinity)
        let degenerate = DeviceEmulationCDPCommandBuilder.computeViewportFrame(
            in: .zero,
            viewportWidth: 375,
            viewportHeight: 667,
            zoom: .fitToWindow
        )
        #expect(degenerate.frame == .zero)
        #expect(degenerate.effectiveScale == 1.0)
    }

    // MARK: - 4. All 5 Network Throttling CDP Payloads

    @Test("All 5 NetworkThrottlingPreset values generate valid Chromium Network.emulateNetworkConditions JSON")
    func allNetworkThrottlingCDPPayloads() throws {
        #expect(NetworkThrottlingPreset.allCases == [.none, .fast4G, .slow4G, .regular3G, .offline])

        var decodedByPreset: [NetworkThrottlingPreset: [String: Any]] = [:]
        for preset in NetworkThrottlingPreset.allCases {
            let cmd = DeviceEmulationCDPCommandBuilder.emulateNetworkConditions(preset)
            #expect(cmd.method == "Network.emulateNetworkConditions")
            let json = try decodeJSON(cmd.paramsJSON)
            #expect(json["offline"] as? Bool == preset.isOffline)
            #expect(json["latency"] as? Double == preset.latencyMs)
            #expect(json["downloadThroughput"] as? Double == preset.downloadThroughputBytesPerSec)
            #expect(json["uploadThroughput"] as? Double == preset.uploadThroughputBytesPerSec)
            #expect(json["connectionType"] as? String == preset.cdpConnectionType)
            decodedByPreset[preset] = json
        }

        // Verify semantic throttling invariants
        #expect(decodedByPreset[.none]?["offline"] as? Bool == false)
        #expect(decodedByPreset[.none]?["downloadThroughput"] as? Double == -1)
        #expect(decodedByPreset[.none]?["uploadThroughput"] as? Double == -1)
        #expect(decodedByPreset[.none]?["latency"] as? Double == 0)

        #expect(decodedByPreset[.offline]?["offline"] as? Bool == true)
        #expect(decodedByPreset[.offline]?["downloadThroughput"] as? Double == 0)
        #expect(decodedByPreset[.offline]?["uploadThroughput"] as? Double == 0)

        // Monotonicity: Fast 4G > Slow 4G > 3G throughput; Fast 4G < Slow 4G < 3G latency
        let fastDown = try #require(decodedByPreset[.fast4G]?["downloadThroughput"] as? Double)
        let slowDown = try #require(decodedByPreset[.slow4G]?["downloadThroughput"] as? Double)
        let g3Down = try #require(decodedByPreset[.regular3G]?["downloadThroughput"] as? Double)
        #expect(fastDown > slowDown)
        #expect(slowDown > g3Down)
        #expect(g3Down > 0)

        let fastLatency = try #require(decodedByPreset[.fast4G]?["latency"] as? Double)
        let slowLatency = try #require(decodedByPreset[.slow4G]?["latency"] as? Double)
        let g3Latency = try #require(decodedByPreset[.regular3G]?["latency"] as? Double)
        #expect(fastLatency > 0)
        #expect(fastLatency < slowLatency)
        #expect(slowLatency < g3Latency)
    }

    // MARK: - 5. Input Clamping & Exit Reset Commands

    @Test("Dimension clamping strictly enforces 240...3840 and disableCommands clears metrics, UA, touch, and throttling")
    func dimensionClampingAndDisableCommands() throws {
        // Clamping boundaries
        #expect(DeviceEmulationState.clampDimension(-100) == 240)
        #expect(DeviceEmulationState.clampDimension(0) == 240)
        #expect(DeviceEmulationState.clampDimension(239) == 240)
        #expect(DeviceEmulationState.clampDimension(240) == 240)
        #expect(DeviceEmulationState.clampDimension(375) == 375)
        #expect(DeviceEmulationState.clampDimension(3840) == 3840)
        #expect(DeviceEmulationState.clampDimension(9999) == 3840)

        var state = DeviceEmulationState.defaultState
        state.setCustomDimensions(width: 100, height: 5000)
        #expect(state.width == 240)
        #expect(state.height == 3840)
        #expect(state.preset == .responsive)

        // Active command batch contains all 4 overrides
        let activeState = DeviceEmulationState(
            isEnabled: true,
            preset: .pixel7,
            zoom: .p75,
            networkThrottling: .slow4G
        )
        let activeCommands = DeviceEmulationCDPCommandBuilder.commands(for: activeState)
        #expect(activeCommands.map(\.method) == [
            "Emulation.setDeviceMetricsOverride",
            "Emulation.setUserAgentOverride",
            "Emulation.setTouchEmulationEnabled",
            "Network.emulateNetworkConditions",
        ])
        let uaJSON = try decodeJSON(activeCommands[1].paramsJSON)
        #expect(uaJSON["userAgent"] as? String == DeviceEmulationPreset.pixel7.userAgent)
        let touchJSON = try decodeJSON(activeCommands[2].paramsJSON)
        #expect(touchJSON["enabled"] as? Bool == true)
        #expect(touchJSON["maxTouchPoints"] as? Int == 5)

        // Disabled state produces complete reset sequence
        var disabledState = activeState
        disabledState.isEnabled = false
        let resetCommands = DeviceEmulationCDPCommandBuilder.commands(for: disabledState)
        #expect(resetCommands == DeviceEmulationCDPCommandBuilder.disableCommands())
        #expect(resetCommands.map(\.method) == [
            "Emulation.clearDeviceMetricsOverride",
            "Emulation.setUserAgentOverride",
            "Emulation.setTouchEmulationEnabled",
            "Network.emulateNetworkConditions",
        ])
        #expect(resetCommands[0].paramsJSON == "{}")
        #expect(try decodeJSON(resetCommands[1].paramsJSON)["userAgent"] as? String == "")
        #expect(try decodeJSON(resetCommands[2].paramsJSON)["enabled"] as? Bool == false)
        #expect(try decodeJSON(resetCommands[2].paramsJSON)["maxTouchPoints"] as? Int == 0)
        let resetNet = try decodeJSON(resetCommands[3].paramsJSON)
        #expect(resetNet["offline"] as? Bool == false)
        #expect(resetNet["downloadThroughput"] as? Double == -1)
    }

    // MARK: - 6. Pure AppKit Toolbar View Behavior & Narrow-Window Safety

    @Test("DeviceEmulationToolbarView renders at 34pt height, exposes native NSMenus, clamps edits, emits callbacks, and never expands narrow NSWindows")
    func toolbarViewInteractionsAndNarrowWindowLayout() {
        _ = NSApplication.shared
        let toolbar = DeviceEmulationToolbarView(initialState: .defaultState)

        var emittedStates: [DeviceEmulationState] = []
        var closeCount = 0
        toolbar.onEmulationStateChanged = { emittedStates.append($0) }
        toolbar.onCloseRequested = { closeCount += 1 }

        // Initial default state: iPhone SE 375 × 667
        #expect(DeviceEmulationToolbarView.toolbarHeight == 34)
        #expect(toolbar.presetButtonTitle == "iPhone SE")
        #expect(toolbar.widthFieldText == "375")
        #expect(toolbar.heightFieldText == "667")
        #expect(toolbar.networkButtonTitle == "No throttling")

        // Native menus contain expected items, checkmarks & strongly retained targets
        let presetMenu = toolbar.buildPresetMenu()
        // Responsive + separator + 6 hardware presets = 8 menu items
        #expect(presetMenu.items.count == 8)
        #expect(presetMenu.items.first(where: { $0.state == .on })?.title.hasPrefix("iPhone SE") == true)
        #expect(presetMenu.items.filter { !$0.isSeparatorItem }.allSatisfy { $0.target != nil })

        let zoomMenu = toolbar.buildZoomMenu()
        #expect(zoomMenu.items.map(\.title) == ["Fit to window", "50%", "75%", "100%", "125%"])
        #expect(zoomMenu.items.first?.state == .on)
        #expect(zoomMenu.items.allSatisfy { $0.target != nil })

        let netMenu = toolbar.buildNetworkThrottlingMenu()
        #expect(netMenu.items.map(\.title) == ["No throttling", "Fast 4G", "Slow 4G", "3G", "Offline"])
        #expect(netMenu.items.first?.state == .on)
        #expect(netMenu.items.allSatisfy { $0.target != nil })

        // Executing built menu items directly must invoke handlers without dangling targets
        zoomMenu.performActionForItem(at: 1) // 50%
        #expect(toolbar.state.zoom == .p50)
        netMenu.performActionForItem(at: 1) // Fast 4G
        #expect(toolbar.state.networkThrottling == .fast4G)
        presetMenu.performActionForItem(at: 5) // Pixel 7
        #expect(toolbar.state.preset == .pixel7)

        // Switching preset -> updates UI and emits state
        toolbar.selectPreset(.iPadAir)
        #expect(toolbar.state.preset == .iPadAir)
        #expect(toolbar.widthFieldText == "820")
        #expect(toolbar.heightFieldText == "1180")
        #expect(emittedStates.last?.preset == .iPadAir)

        // Rotating -> swaps W & H
        toolbar.toggleOrientation()
        #expect(toolbar.widthFieldText == "1180")
        #expect(toolbar.heightFieldText == "820")
        #expect(emittedStates.last?.isLandscape == true)

        // Out-of-range & non-numeric dimension input clamping
        toolbar.commitDimensions(widthText: "50", heightText: "99999")
        #expect(toolbar.state.width == 240)
        #expect(toolbar.state.height == 3840)
        #expect(toolbar.state.preset == .responsive)
        #expect(toolbar.widthFieldText == "240")
        #expect(toolbar.heightFieldText == "3840")

        let countBeforeInvalid = emittedStates.count
        toolbar.commitDimensions(widthText: "abc", heightText: "")
        #expect(toolbar.state.width == 240)
        #expect(toolbar.state.height == 3840)
        #expect(emittedStates.count == countBeforeInvalid)

        // Zoom & Network throttling
        toolbar.selectZoom(.p75)
        #expect(toolbar.zoomButtonTitle == "75%")
        #expect(emittedStates.last?.zoom == .p75)

        toolbar.selectNetworkThrottling(.offline)
        #expect(toolbar.networkButtonTitle == "Offline")
        #expect(emittedStates.last?.networkThrottling == .offline)

        // Narrow NSWindow layout check: toolbar must stay 34pt tall and never force window wider than 300pt
        let hostWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 300, height: 200),
            styleMask: [.titled, .resizable],
            backing: .buffered,
            defer: false
        )
        hostWindow.isReleasedWhenClosed = false
        defer {
            toolbar.onEmulationStateChanged = nil
            toolbar.onCloseRequested = nil
            toolbar.removeFromSuperview()
            hostWindow.makeFirstResponder(nil)
            hostWindow.contentView = nil
            hostWindow.orderOut(nil)
            hostWindow.close()
        }
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 300, height: 200))
        hostWindow.contentView = container
        container.addSubview(toolbar)
        NSLayoutConstraint.activate([
            toolbar.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            toolbar.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            toolbar.topAnchor.constraint(equalTo: container.topAnchor),
        ])
        container.layoutSubtreeIfNeeded()
        #expect(toolbar.frame.height == 34)
        #expect(hostWindow.frame.width <= 300.5)

        // Close button disables emulation & fires close callback
        toolbar.closeDeviceMode()
        #expect(toolbar.state.isEnabled == false)
        #expect(emittedStates.last?.isEnabled == false)
        #expect(closeCount == 1)
    }
}
