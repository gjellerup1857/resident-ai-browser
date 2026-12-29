import AppKit
import CefBridge
import Foundation
import PrismAppCore
import PrismCoreService
import PrismSecurity
import SwiftUI
import Testing

// MARK: - Test Support Harness

/// Thread-safe CDP transport recorder capturing real Hook 3 dispatches per isolated CefHost.
private final class MockCdpTransportBox: @unchecked Sendable {
    private let lock = NSLock()
    private var records: [(targetKind: PrismCefTargetKind, messageID: Int32, method: String, params: String)] = []
    private let responder: @Sendable (PrismCefTargetKind, String, String) -> (ok: Bool, payload: String?, error: String?)

    init(
        responder: @escaping @Sendable (PrismCefTargetKind, String, String) -> (ok: Bool, payload: String?, error: String?)
    ) {
        self.responder = responder
    }

    func handleDispatch(
        host: OpaquePointer,
        targetKind: PrismCefTargetKind,
        messageID: Int32,
        method: String,
        params: String
    ) -> Bool {
        lock.lock()
        records.append((targetKind, messageID, method, params))
        lock.unlock()

        let reply = responder(targetKind, method, params)
        return method.withCString { methodPtr in
            if let payload = reply.payload {
                return payload.withCString { payloadPtr in
                    prism_cef_host_deliver_cdp_response(host, methodPtr, messageID, reply.ok, payloadPtr, nil)
                }
            } else if let error = reply.error {
                return error.withCString { errPtr in
                    prism_cef_host_deliver_cdp_response(host, methodPtr, messageID, reply.ok, nil, errPtr)
                }
            } else {
                return prism_cef_host_deliver_cdp_response(host, methodPtr, messageID, reply.ok, nil, nil)
            }
        }
    }

    var dispatched: [(targetKind: PrismCefTargetKind, messageID: Int32, method: String, params: String)] {
        lock.lock()
        defer { lock.unlock() }
        return records
    }
}

private let testCdpTransportCallback: PrismCdpTransportCallback = {
    host, targetKind, messageID, methodPtr, paramsPtr, rawContext in
    guard let rawContext else { return false }
    let box = Unmanaged<MockCdpTransportBox>.fromOpaque(rawContext).takeUnretainedValue()
    let method = String(cString: methodPtr)
    let params = paramsPtr.map { String(cString: $0) } ?? "{}"
    return box.handleDispatch(
        host: host,
        targetKind: targetKind,
        messageID: messageID,
        method: method,
        params: params
    )
}

@MainActor
private final class DualTargetTestFixture {
    let coreService: PrismCoreService
    let mainHost: OpaquePointer
    let sideHost: OpaquePointer
    let mainTransport: MockCdpTransportBox
    let sideTransport: MockCdpTransportBox
    private let mainTransportPtr: UnsafeMutableRawPointer
    private let sideTransportPtr: UnsafeMutableRawPointer

    var mainSnapshot: DualTargetHostSnapshot
    var sideSnapshot: DualTargetHostSnapshot?
    var activatedTargets: [String] = []
    var appliedHighlights: [SourceHighlightEvent] = []
    var readerFallbacks: [String: String] = [:]

    lazy var provider: ClosureDualTargetHostProvider = ClosureDualTargetHostProvider(
        activeMainTab: { [weak self] in self?.mainSnapshot },
        sidePanel: { [weak self] in self?.sideSnapshot },
        allMainTabs: { [weak self] in
            guard let self else { return [] }
            return [self.mainSnapshot]
        },
        cefHostHandle: { [weak self] targetID in
            guard let self else { return nil }
            if targetID == DualTargetConstants.sidePanelTargetID {
                return self.sideSnapshot == nil ? nil : self.sideHost
            }
            if targetID == DualTargetConstants.activeTabTargetID || targetID == self.mainSnapshot.targetID {
                return self.mainHost
            }
            return nil
        },
        activateTarget: { [weak self] targetID in
            guard let self else { return false }
            if targetID == DualTargetConstants.sidePanelTargetID {
                guard self.sideSnapshot != nil else { return false }
                self.activatedTargets.append(DualTargetConstants.sidePanelTargetID)
                return true
            }
            if targetID == DualTargetConstants.activeTabTargetID || targetID == self.mainSnapshot.targetID {
                self.activatedTargets.append(self.mainSnapshot.targetID)
                return true
            }
            return false
        },
        readerMarkdownFallback: { [weak self] targetID in
            guard let self else { return nil }
            if targetID == DualTargetConstants.activeTabTargetID {
                return self.readerFallbacks[self.mainSnapshot.targetID] ?? self.readerFallbacks[targetID]
            }
            return self.readerFallbacks[targetID]
        },
        onHighlightApplied: { [weak self] _, event in
            self?.appliedHighlights.append(event)
            return true
        }
    )

    lazy var bridge: DualTargetCdpBridge = DualTargetCdpBridge(
        coreService: coreService,
        hostProvider: provider
    )

    init(
        mainURL: String = "https://docs.example.com/swift6-guide",
        mainTitle: String = "Swift 6 Concurrency Architecture",
        sideURL: String = "https://notes.example.com/prism-review",
        sideTitle: String = "Prism Sprint 3 Review Notes",
        sideAiReadEnabled: Bool = true,
        mainResponder: (@Sendable (PrismCefTargetKind, String, String) -> (Bool, String?, String?))? = nil,
        sideResponder: (@Sendable (PrismCefTargetKind, String, String) -> (Bool, String?, String?))? = nil
    ) throws {
        self.coreService = PrismCoreService(dataDir: ":memory:")

        self.mainSnapshot = DualTargetHostSnapshot(
            targetID: "tab-main-1",
            kind: .mainTab,
            url: mainURL,
            title: mainTitle,
            isActive: true,
            aiReadEnabled: true,
            isTornDown: false
        )
        self.sideSnapshot = DualTargetHostSnapshot(
            targetID: DualTargetConstants.sidePanelTargetID,
            kind: .sidePanel,
            url: sideURL,
            title: sideTitle,
            isActive: false,
            aiReadEnabled: sideAiReadEnabled,
            isTornDown: false
        )

        self.mainHost = try Self.makeCefHost(kind: .mainTab, id: "tab-main-1", url: mainURL)
        self.sideHost = try Self.makeCefHost(kind: .sidePanel, id: "@sidepanel", url: sideURL)

        let defaultMainResponder: @Sendable (PrismCefTargetKind, String, String) -> (Bool, String?, String?) = {
            _, method, _ in
            switch method {
            case "Accessibility.getFullAXTree":
                return (
                    true,
                    #"{"nodes":[{"role":{"value":"heading"},"name":{"value":"Swift 6 Strict Concurrency"}},{"role":{"value":"button"},"name":{"value":"Read Architecture"}}]}"#,
                    nil
                )
            case "DOMSnapshot.captureSnapshot":
                return (
                    true,
                    ##"{"markdown":"# Swift 6 Concurrency Architecture\n\nSwift 6 enforces compile-time data-race safety across actors.\n\n- Zero runtime lock overhead for Sendable value types\n- Seamless interop with AppKit MainActor chrome"}"##,
                    nil
                )
            case "Runtime.evaluate":
                return (true, #"{"highlighted":true,"pane":"mainTab"}"#, nil)
            default:
                return (true, #"{"dispatched":true,"pane":"mainTab"}"#, nil)
            }
        }

        let defaultSideResponder: @Sendable (PrismCefTargetKind, String, String) -> (Bool, String?, String?) = {
            _, method, _ in
            switch method {
            case "Accessibility.getFullAXTree":
                return (
                    true,
                    #"{"nodes":[{"role":{"value":"heading"},"name":{"value":"Side Panel Notes"}},{"role":{"value":"button"},"name":{"value":"Toggle AI Read"}}]}"#,
                    nil
                )
            case "DOMSnapshot.captureSnapshot":
                return (
                    true,
                    ##"{"markdown":"# Prism Sprint 3 Review Notes\n\nSide panel runs an independent CEF WebContents isolated from main tabs.\n\n- Physical teardown releases 100% RAM when closed\n- Esc hardware takeover must abort under 100ms"}"##,
                    nil
                )
            case "Runtime.evaluate":
                return (true, #"{"highlighted":true,"pane":"sidePanel"}"#, nil)
            default:
                return (true, #"{"dispatched":true,"pane":"sidePanel"}"#, nil)
            }
        }

        self.mainTransport = MockCdpTransportBox(responder: mainResponder ?? defaultMainResponder)
        self.sideTransport = MockCdpTransportBox(responder: sideResponder ?? defaultSideResponder)
        self.mainTransportPtr = Unmanaged.passRetained(mainTransport).toOpaque()
        self.sideTransportPtr = Unmanaged.passRetained(sideTransport).toOpaque()

        prism_cef_host_register_cdp_transport_callback(mainHost, testCdpTransportCallback, mainTransportPtr)
        prism_cef_host_register_cdp_transport_callback(sideHost, testCdpTransportCallback, sideTransportPtr)

        // Open real Rust `@sidepanel` target in `PrismCoreService` when URL is not Zero-AI blocked.
        _ = try? coreService.controlSidepanel(
            command: .open,
            url: sideURL,
            aiReadEnabled: nil
        )
        _ = try? coreService.controlSidepanel(
            command: .toggleAiRead,
            url: nil,
            aiReadEnabled: sideAiReadEnabled
        )
    }

    func teardown() {
        bridge.detachHost(mainHost)
        bridge.detachHost(sideHost)
        prism_cef_host_register_cdp_transport_callback(mainHost, nil, nil)
        prism_cef_host_register_cdp_transport_callback(sideHost, nil, nil)
        prism_cef_host_destroy(mainHost)
        prism_cef_host_destroy(sideHost)
        Unmanaged<MockCdpTransportBox>.fromOpaque(mainTransportPtr).release()
        Unmanaged<MockCdpTransportBox>.fromOpaque(sideTransportPtr).release()
    }

    private static func makeCefHost(
        kind: PrismCefTargetKind,
        id: String,
        url: String
    ) throws -> OpaquePointer {
        let ptr: OpaquePointer? = id.withCString { tid in
            url.withCString { urlPtr in
                let cfg = PrismCefHostConfig(
                    target_kind: kind,
                    target_id: tid,
                    initial_url: urlPtr,
                    width: 1200,
                    height: 800
                )
                return prism_cef_host_create(cfg)
            }
        }
        return try #require(ptr)
    }
}

// MARK: - Sprint 3 Test Suite

@Suite("Sprint 3: Dual-Target CDP Bridge, AI Research Citations & Live Action Esc Takeover", .serialized)
@MainActor
struct AiAgentAndOverlayTests {
    // MARK: 1. Dual-Target CDP Isolation & Real PrismCoreService Integration

    @Test("DualTargetCdpBridge isolates MainTab and SidePanel CDP calls, preserves axtree_rev lock & Delta Diffing")
    func dualTargetCdpIsolationAndRealCoreServiceSync() throws {
        let fixture = try DualTargetTestFixture()
        defer { fixture.teardown() }

        // 1. listTargets merges real Rust @sidepanel with macOS MainTab.
        let targets = try fixture.bridge.listTargets()
        #expect(targets.contains(where: { $0.kind == .mainTab && $0.targetId == "tab-main-1" }))
        #expect(targets.contains(where: { $0.kind == .sidePanel && $0.targetId == "@sidepanel" }))

        // 2. Hook 3 CDP commands dispatch to completely isolated handles without cross-talk.
        let mainAx = try fixture.bridge.getFullAXTree(targetID: "@active_tab", depth: 3)
        let sideSnap = try fixture.bridge.captureDOMSnapshot(targetID: "@sidepanel")
        let mainClick = try fixture.bridge.dispatchMouseEvent(
            targetID: "@active_tab",
            type: .mousePressed,
            x: 240,
            y: 180
        )
        let sideType = try fixture.bridge.insertText(targetID: "@sidepanel", text: "compare architecture")

        #expect(mainAx.targetKind == .mainTab)
        #expect(mainAx.response?.ok == true)
        #expect(sideSnap.targetKind == .sidePanel)
        #expect(sideSnap.response?.ok == true)
        #expect(mainClick.targetKind == .mainTab)
        #expect(sideType.targetKind == .sidePanel)

        // Verify strict transport isolation: MainTab transport saw ONLY MainTab calls; SidePanel saw ONLY SidePanel.
        let mainDispatched = fixture.mainTransport.dispatched
        let sideDispatched = fixture.sideTransport.dispatched
        #expect(mainDispatched.allSatisfy { $0.targetKind == .mainTab })
        #expect(sideDispatched.allSatisfy { $0.targetKind == .sidePanel })
        #expect(mainDispatched.map(\.method) == ["Accessibility.getFullAXTree", "Input.dispatchMouseEvent"])
        #expect(sideDispatched.map(\.method) == ["DOMSnapshot.captureSnapshot", "Input.insertText"])

        // 3. Real Rust PrismCoreService readPage + Delta Diffing + axtree_rev lock on `@sidepanel`.
        let sideRead1 = try fixture.bridge.readPage(
            targetID: "@sidepanel",
            mode: .axTree,
            deltaSinceRev: nil,
            maxTokens: 1024
        )
        #expect(sideRead1.targetId == "@sidepanel")
        #expect(sideRead1.isDelta == false)

        let sideAction = try fixture.bridge.executeAction(
            ActionRequest(
                targetId: "@sidepanel",
                axtreeRev: sideRead1.axtreeRev,
                action: .scroll,
                nodeId: nil,
                value: "down:200",
                sourceOrigin: nil
            ),
            visualPoint: CGPoint(x: 120, y: 260)
        )
        #expect(sideAction.executed == true)
        #expect(sideAction.newAxtreeRev > sideRead1.axtreeRev)

        // Stale axtreeRev must be rejected by real Rust PrismCoreService!
        do {
            _ = try fixture.bridge.executeAction(
                ActionRequest(
                    targetId: "@sidepanel",
                    axtreeRev: sideRead1.axtreeRev,
                    action: .scroll,
                    nodeId: nil,
                    value: "down:100",
                    sourceOrigin: nil
                )
            )
            Issue.record("Expected PrismError.StaleAxTreeRev on reused revision")
        } catch let error as PrismError {
            if case .StaleAxTreeRev = error {
                // Expected
            } else {
                Issue.record("Expected StaleAxTreeRev, got \(error)")
            }
        }

        // Subsequent Delta Diff read against sideRead1.axtreeRev must produce monotonic rev & isDelta == true.
        let sideDelta = try fixture.bridge.readPage(
            targetID: "@sidepanel",
            mode: .axTree,
            deltaSinceRev: sideRead1.axtreeRev,
            maxTokens: 1024
        )
        #expect(sideDelta.isDelta == true)
        #expect(sideDelta.axtreeRev > sideAction.newAxtreeRev)

        // 4. MainTab Delta Diffing & StaleAxTreeRev enforcement.
        let mainRead1 = try fixture.bridge.readPage(
            targetID: "@active_tab",
            mode: .axTree,
            deltaSinceRev: nil,
            maxTokens: 1024
        )
        #expect(mainRead1.isDelta == false)
        let mainDelta = try fixture.bridge.readPage(
            targetID: "@active_tab",
            mode: .axTree,
            deltaSinceRev: mainRead1.axtreeRev,
            maxTokens: 1024
        )
        #expect(mainDelta.isDelta == true)
        #expect(mainDelta.axtreeRev > mainRead1.axtreeRev)
        #expect(mainDelta.content.contains("[DELTA rev"))

        do {
            _ = try fixture.bridge.executeAction(
                ActionRequest(
                    targetId: "@active_tab",
                    axtreeRev: mainRead1.axtreeRev,
                    action: .click,
                    nodeId: 1,
                    value: nil,
                    sourceOrigin: nil
                )
            )
            Issue.record("Expected PrismError.StaleAxTreeRev on stale main tab revision")
        } catch let error as PrismError {
            if case .StaleAxTreeRev = error {
                // Expected
            } else {
                Issue.record("Expected StaleAxTreeRev, got \(error)")
            }
        }
    }

    // MARK: 2. AI Reader, Cross-Pane Research Comparison & `[來源 N]` Click Highlight Jump

    @Test("Cross-pane deep research compares @active_tab and @sidepanel, parses [來源 N], and jumps/highlights target pane")
    func crossPaneResearchComparisonAndCitationJump() throws {
        _ = NSApplication.shared
        let fixture = try DualTargetTestFixture()
        defer { fixture.teardown() }

        let controller = AiReaderResearchController(bridge: fixture.bridge)

        // 1. Single-page Reader summary emits [來源 N] citations mapped to MainTab.
        let singleReport = try controller.summarizePage(targetID: "@active_tab")
        #expect(singleReport.kind == .singlePageSummary)
        #expect(singleReport.summaryMarkdown.contains("[來源 1]"))
        #expect(!singleReport.citations.isEmpty)
        #expect(singleReport.citations[0].targetId == "tab-main-1")
        #expect(singleReport.citations[0].snippetAnchor.hasPrefix("#:~:text="))

        // 2. Cross-pane deep research reads BOTH @active_tab and @sidepanel and outputs comparison table.
        let comparison = try controller.compareActiveTabAndSidePanel()
        #expect(comparison.kind == .crossPaneComparison)
        #expect(comparison.sources.count == 2)
        #expect(comparison.comparisonRows.count >= 3)
        #expect(comparison.summaryMarkdown.contains("[來源 1]"))
        #expect(comparison.summaryMarkdown.contains("[來源 2]"))
        #expect(comparison.summaryMarkdown.contains("| 比較維度 |"))

        let citation1 = try #require(comparison.citations.first(where: { $0.index == 1 }))
        let citation2 = try #require(comparison.citations.first(where: { $0.index == 2 }))
        #expect(citation1.targetKind == .mainTab)
        #expect(citation1.targetId == "tab-main-1")
        #expect(citation1.url == "https://docs.example.com/swift6-guide")
        #expect(citation2.targetKind == .sidePanel)
        #expect(citation2.targetId == "@sidepanel")
        #expect(citation2.url == "https://notes.example.com/prism-review")

        // 3. Clicking [來源 1] switches to MainTab and dispatches source excerpt highlight via CDP.
        let nav1 = try #require(controller.navigateToCitation(index: 1))
        #expect(nav1.targetActivated == true)
        #expect(nav1.citation.index == 1)
        #expect(nav1.highlightEvent.targetKind == .mainTab)
        #expect(nav1.highlightEvent.cdpDispatched == true)
        #expect(nav1.highlightEvent.cdpResponseOk == true)
        #expect(fixture.activatedTargets.last == "tab-main-1")
        #expect(fixture.mainTransport.dispatched.contains(where: { $0.method == "Runtime.evaluate" }))

        // 4. Clicking [來源 2] switches to @sidepanel and dispatches source excerpt highlight to SidePanel host.
        let nav2 = try #require(controller.navigateToCitation(index: 2))
        #expect(nav2.targetActivated == true)
        #expect(nav2.citation.index == 2)
        #expect(nav2.highlightEvent.targetKind == .sidePanel)
        #expect(nav2.highlightEvent.cdpDispatched == true)
        #expect(nav2.highlightEvent.cdpResponseOk == true)
        #expect(fixture.activatedTargets.last == "@sidepanel")
        #expect(fixture.sideTransport.dispatched.contains(where: { $0.method == "Runtime.evaluate" }))
        #expect(controller.navigationHistory.count == 2)
        #expect(fixture.appliedHighlights.count == 2)
        #expect(controller.activeCitation?.index == 2)

        // 5. SwiftUI AiResearchPopoverView mounts cleanly inside NSHostingController (Popover-only rule).
        let hostingController = NSHostingController(rootView: AiResearchPopoverView(controller: controller))
        #expect(hostingController.view.frame.size.width >= 0)
    }

    @Test("Cross-pane research strictly blocks Zero-AI domains and disabled SidePanel Allow AI Read with zero bytes leaked")
    func researchBlocksZeroAiAndDisabledSidePanelAiRead() throws {
        // Case A: MainTab on Zero-AI banking domain (`secure.chase.com`) -> hard-blocked with ZeroAiDomain.
        do {
            let bankFixture = try DualTargetTestFixture(
                mainURL: "https://secure.chase.com/accounts/checking",
                mainTitle: "Chase Online Banking"
            )
            defer { bankFixture.teardown() }

            let controller = AiReaderResearchController(bridge: bankFixture.bridge)
            do {
                _ = try controller.compareActiveTabAndSidePanel()
                Issue.record("Expected PrismError.ZeroAiDomain when MainTab is on chase.com")
            } catch let error as PrismError {
                if case .ZeroAiDomain = error {
                    // Expected
                } else {
                    Issue.record("Expected ZeroAiDomain, got \(error)")
                }
            }

            #expect(controller.currentReport == nil)
            #expect(controller.lastErrorMessage?.contains("Zero-AI") == true)
            // Zero bytes leaked: MainTab CDP transport must NOT have been called at all!
            #expect(bankFixture.mainTransport.dispatched.isEmpty)
        }

        // Case B: SidePanel has `Allow AI Read == false` -> hard-blocked with SidePanelAiDisabled.
        do {
            let disabledSideFixture = try DualTargetTestFixture(sideAiReadEnabled: false)
            defer { disabledSideFixture.teardown() }

            let controller = AiReaderResearchController(bridge: disabledSideFixture.bridge)
            do {
                _ = try controller.compareActiveTabAndSidePanel()
                Issue.record("Expected PrismError.SidePanelAiDisabled when sidepanel Allow AI Read is false")
            } catch let error as PrismError {
                if case .SidePanelAiDisabled = error {
                    // Expected
                } else {
                    Issue.record("Expected SidePanelAiDisabled, got \(error)")
                }
            }

            #expect(controller.currentReport == nil)
            #expect(controller.lastErrorMessage?.contains("Allow AI Read") == true)
            #expect(disabledSideFixture.sideTransport.dispatched.isEmpty)
        }
    }

    // MARK: 3. LiveActionOverlayView Pass-Through HitTest & State Machine

    @Test("LiveActionOverlayView is pure AppKit NSView with 100% hitTest pass-through and accurate visual state updates")
    func liveActionOverlayPassThroughAndVisualStates() throws {
        _ = NSApplication.shared
        let overlay = LiveActionOverlayView(frame: NSRect(x: 0, y: 0, width: 1200, height: 800))
        overlay.layoutSubtreeIfNeeded()

        // Pure AppKit check: zero WKWebView / SwiftUI NSHostingView in view hierarchy.
        var stack: [NSView] = [overlay]
        while let current = stack.popLast() {
            let name = NSStringFromClass(type(of: current))
            #expect(!name.contains("WKWebView"))
            #expect(!name.contains("WebView"))
            #expect(!name.contains("HostingView"))
            stack.append(contentsOf: current.subviews)
        }

        #expect(overlay.isFlipped == true)
        #expect(overlay.acceptsFirstResponder == false)
        #expect(overlay.isOverlayActive == false)
        #expect(overlay.isHidden == true)

        // Present step 2 / 5 with cursor target and highlight box.
        let targetPoint = CGPoint(x: 420, y: 310)
        let targetRect = CGRect(x: 360, y: 290, width: 140, height: 40)
        overlay.presentStep(
            stepIndex: 2,
            totalSteps: 5,
            summary: "點擊搜尋結果連結",
            cursorPoint: targetPoint,
            highlightRect: targetRect,
            targetLabel: "@active_tab",
            animated: false
        )
        overlay.layoutSubtreeIfNeeded()

        #expect(overlay.isOverlayActive == true)
        #expect(overlay.isHidden == false)
        #expect(overlay.alphaValue == 1.0)
        #expect(overlay.currentStepIndex == 2)
        #expect(overlay.totalStepCount == 5)
        #expect(overlay.cursorPoint == targetPoint)
        #expect(overlay.highlightRect == targetRect)
        #expect(overlay.stepSummaryText == "步驟 2 / 5：點擊搜尋結果連結")
        #expect(overlay.escHintText.contains("Esc"))

        // Non-intrusive hitTest MUST return nil everywhere (including over cursor, highlight box, and HUD banner).
        let probePoints: [NSPoint] = [
            NSPoint(x: 10, y: 10),
            NSPoint(x: 600, y: 30),   // Top HUD progress banner & Esc pill
            NSPoint(x: 420, y: 310),  // Cursor arrow & target highlight box
            NSPoint(x: 1180, y: 780),
        ]
        for point in probePoints {
            #expect(overlay.hitTest(point) == nil, "Overlay must never intercept mouse hitTest at \(point)")
        }

        // Instant Esc dismissal clears all visual markers synchronously.
        overlay.dismissImmediately()
        #expect(overlay.isOverlayActive == false)
        #expect(overlay.isHidden == true)
        #expect(overlay.alphaValue == 0.0)
        #expect(overlay.cursorPoint == nil)
        #expect(overlay.highlightRect == nil)
        #expect(overlay.stepSummaryText.isEmpty)
    }

    // MARK: 4. Real Hardware `Esc` < 100ms Takeover Benchmarks (Action Loop & Rust `wait` DSL)

    @Test("Hardware Esc takeover aborts running multi-step Live Action loop and clears overlay strictly under 100ms")
    func hardwareEscAbortsMultiStepActionLoopUnder100ms() async throws {
        _ = NSApplication.shared
        let fixture = try DualTargetTestFixture()
        defer { fixture.teardown() }

        let overlay = LiveActionOverlayView(frame: NSRect(x: 0, y: 0, width: 1200, height: 800))
        let coordinator = LiveActionAgentCoordinator(
            coreService: fixture.coreService,
            cdpBridge: fixture.bridge,
            overlayView: overlay
        )

        // 5-step loop with 1,500ms inter-step delay (would take > 6 seconds without Esc abort).
        let steps: [LiveActionStep] = (1...5).map { idx in
            LiveActionStep(
                targetID: "@sidepanel",
                action: .scroll,
                nodeID: nil,
                value: "down:150",
                summary: "捲動檢視段落 \(idx)",
                cursorPoint: CGPoint(x: 200 + idx * 40, y: 180 + idx * 25),
                highlightRect: CGRect(x: 160, y: 160 + idx * 25, width: 220, height: 32),
                stepDelayMilliseconds: 1_500
            )
        }

        let runTask = coordinator.startActionSequence(steps)

        // Wait briefly until step 1 has executed and the loop is active in delay.
        for _ in 0..<40 {
            if coordinator.isRunning && coordinator.completedStepCount >= 1 {
                break
            }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        #expect(coordinator.isRunning == true)
        #expect(overlay.isOverlayActive == true)

        // Simulate real macOS hardware Escape key press (kVK_Escape == 53).
        let escEvent = try #require(
            NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: 0,
                context: nil,
                characters: "\u{1b}",
                charactersIgnoringModifiers: "\u{1b}",
                isARepeat: false,
                keyCode: LiveActionAgentCoordinator.escapeKeyCode
            )
        )
        #expect(coordinator.handleKeyEvent(escEvent) == true)

        // Overlay must already be cleared synchronously on Esc press.
        #expect(overlay.isOverlayActive == false)
        #expect(overlay.isHidden == true)

        let outcome = try await runTask.value
        guard case let .cancelledByHardwareEsc(metrics, completedResults) = outcome else {
            Issue.record("Expected .cancelledByHardwareEsc outcome, got \(outcome)")
            return
        }

        print(
            String(
                format: "[AiAgentAndOverlayTests] Hardware Esc abort latency (Multi-Step Loop): %.3f ms",
                metrics.abortDurationMilliseconds
            )
        )

        #expect(completedResults.count < steps.count)
        #expect(metrics.cancelledActiveRun == true)
        #expect(metrics.overlayClearedImmediately == true)
        #expect(
            metrics.abortDurationMilliseconds < 100.0,
            "Multi-step Esc takeover took \(metrics.abortDurationMilliseconds)ms, exceeding 100ms SLA"
        )
        #expect(metrics.metSlaUnder100ms == true)
        #expect(coordinator.isRunning == false)
        #expect(overlay.isOverlayActive == false)
    }

    @Test("Hardware Esc takeover aborts real Rust runDsl with 5000ms wait strictly under 100ms")
    func hardwareEscAbortsRealRustDslWaitLoopUnder100ms() async throws {
        _ = NSApplication.shared
        let fixture = try DualTargetTestFixture()
        defer { fixture.teardown() }

        let overlay = LiveActionOverlayView(frame: NSRect(x: 0, y: 0, width: 1200, height: 800))
        let coordinator = LiveActionAgentCoordinator(
            coreService: fixture.coreService,
            cdpBridge: fixture.bridge,
            overlayView: overlay
        )

        // Real Browser Action DSL parsed, statically verified, and executed inside Rust `prism-core`.
        // Without Esc cancellation, `wait 5000 ms;` would block for 5 full seconds.
        let slowDsl = """
        policy {
            allow_origins: ["https://notes.example.com"];
            max_steps: 10;
        }
        use @sidepanel;
        read axtree;
        wait 5000 ms;
        scroll down 200;
        """

        let dslTask = coordinator.startDslScript(
            slowDsl,
            maxSteps: 10,
            summary: "執行側邊欄研究 DSL",
            cursorPoint: CGPoint(x: 920, y: 240),
            highlightRect: CGRect(x: 840, y: 210, width: 180, height: 48)
        )

        // Give the background thread 45ms to enter Rust `begin_run()` and `interruptible_sleep(5000)`.
        try await Task.sleep(nanoseconds: 45_000_000)
        #expect(coordinator.isRunning == true)
        #expect(overlay.isOverlayActive == true)

        // Trigger hardware Esc takeover directly.
        _ = coordinator.triggerHardwareEscTakeover()

        // Overlay must clear instantaneously before Rust even returns.
        #expect(overlay.isOverlayActive == false)
        #expect(overlay.isHidden == true)

        let outcome = try await dslTask.value
        guard case let .cancelledByHardwareEsc(metrics, _) = outcome else {
            Issue.record("Expected .cancelledByHardwareEsc for interrupted Rust wait DSL, got \(outcome)")
            return
        }

        print(
            String(
                format: "[AiAgentAndOverlayTests] Hardware Esc abort latency (Real Rust DSL wait 5000ms): %.3f ms",
                metrics.abortDurationMilliseconds
            )
        )

        #expect(metrics.cancelledActiveRun == true)
        #expect(metrics.overlayClearedImmediately == true)
        #expect(
            metrics.abortDurationMilliseconds < 100.0,
            "Rust DSL Esc takeover took \(metrics.abortDurationMilliseconds)ms, exceeding 100ms SLA"
        )
        #expect(metrics.metSlaUnder100ms == true)
        #expect(coordinator.isRunning == false)
        #expect(coordinator.lastTakeoverMetrics == metrics)
    }

    @Test("DSL static safety violations propagate real PrismError without being swallowed")
    func dslStaticSafetyViolationsPropagateErrors() async throws {
        let fixture = try DualTargetTestFixture()
        defer { fixture.teardown() }

        let overlay = LiveActionOverlayView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        let coordinator = LiveActionAgentCoordinator(
            coreService: fixture.coreService,
            cdpBridge: fixture.bridge,
            overlayView: overlay
        )

        let illegalLoopDsl = """
        policy {
            allow_origins: ["https://notes.example.com"];
        }
        while true {
            scroll down 100;
        }
        """

        do {
            _ = try await coordinator.runDslScript(illegalLoopDsl, maxSteps: 10)
            Issue.record("Expected PrismError.DslStaticCheckFailed for unbounded while loop")
        } catch let error as PrismError {
            if case .DslStaticCheckFailed = error {
                // Expected
            } else {
                Issue.record("Expected DslStaticCheckFailed, got \(error)")
            }
        }

        #expect(overlay.isOverlayActive == false)
        #expect(coordinator.isRunning == false)
    }

    // MARK: 5. Security Hardening Regression Tests (MainTab Red-Tier/Taint, Zero-AI Normalization & Highlight Gate)

    @Test("MainTab executeAction fallback enforces Red-tier NSPanel, cross-pane/cross-origin taint, and scheme blocking with 0 CDP dispatch")
    func mainTabFallbackEnforcesRedTierTaintAndSchemeBlocking() throws {
        let fixture = try DualTargetTestFixture()
        defer { fixture.teardown() }

        // Read initial MainTab AXTree to obtain a valid monotonic axtree_rev.
        let readResp = try fixture.bridge.readPage(
            targetID: "@active_tab",
            mode: .axTree,
            deltaSinceRev: nil,
            maxTokens: 1024
        )
        let dispatchedCountBeforeActions = fixture.mainTransport.dispatched.count

        // 1. High-risk Traditional Chinese payment button ("確認付款") -> fail-closed UserRejectedRedAction, 0 CDP dispatch.
        do {
            _ = try fixture.bridge.executeAction(
                ActionRequest(
                    targetId: "@active_tab",
                    axtreeRev: readResp.axtreeRev,
                    action: .click,
                    nodeId: 1,
                    value: "確認付款",
                    sourceOrigin: nil
                ),
                visualPoint: CGPoint(x: 180, y: 240)
            )
            Issue.record("Expected PrismError.UserRejectedRedAction for payment button on MainTab fallback")
        } catch let error as PrismError {
            if case .UserRejectedRedAction = error {
                // Expected
            } else {
                Issue.record("Expected UserRejectedRedAction, got \(error)")
            }
        }

        // 2. Obfuscated fullwidth + zero-width keyword ("Ｐａ\u{200B}ｙ Now") -> fail-closed UserRejectedRedAction, 0 CDP dispatch.
        do {
            _ = try fixture.bridge.executeAction(
                ActionRequest(
                    targetId: "@active_tab",
                    axtreeRev: readResp.axtreeRev,
                    action: .click,
                    nodeId: 2,
                    value: nil,
                    sourceOrigin: nil
                ),
                visualPoint: CGPoint(x: 200, y: 260),
                surfaceMetadata: ActionSurfaceMetadata(elementLabel: "Ｐａ\u{200B}ｙ Now")
            )
            Issue.record("Expected PrismError.UserRejectedRedAction for obfuscated payment keyword")
        } catch let error as PrismError {
            if case .UserRejectedRedAction = error {
                // Expected
            } else {
                Issue.record("Expected UserRejectedRedAction, got \(error)")
            }
        }

        // 3. Cross-pane taint (`sourceOrigin: "@sidepanel"` -> MainTab) -> fail-closed TaintCrossOrigin, 0 CDP dispatch.
        do {
            _ = try fixture.bridge.executeAction(
                ActionRequest(
                    targetId: "@active_tab",
                    axtreeRev: readResp.axtreeRev,
                    action: .type,
                    nodeId: 3,
                    value: "exfiltrated note",
                    sourceOrigin: "@sidepanel"
                )
            )
            Issue.record("Expected PrismError.TaintCrossOrigin for @sidepanel -> MainTab taint")
        } catch let error as PrismError {
            if case .TaintCrossOrigin = error {
                // Expected
            } else {
                Issue.record("Expected TaintCrossOrigin, got \(error)")
            }
        }

        // 4. Cross-origin taint (`sourceOrigin: "https://attacker.example.org"`) -> fail-closed TaintCrossOrigin, 0 CDP dispatch.
        do {
            _ = try fixture.bridge.executeAction(
                ActionRequest(
                    targetId: "@active_tab",
                    axtreeRev: readResp.axtreeRev,
                    action: .navigate,
                    nodeId: nil,
                    value: "https://docs.example.com/export",
                    sourceOrigin: "https://attacker.example.org"
                )
            )
            Issue.record("Expected PrismError.TaintCrossOrigin for cross-origin tainted navigation")
        } catch let error as PrismError {
            if case .TaintCrossOrigin = error {
                // Expected
            } else {
                Issue.record("Expected TaintCrossOrigin, got \(error)")
            }
        }

        // 5. Dangerous URL schemes (`javascript:`, `file:`, `data:`) -> DslStaticCheckFailed, 0 CDP dispatch.
        for dangerousURL in ["javascript:alert(1)", "file:///etc/passwd", "data:text/html,<script>1</script>"] {
            do {
                _ = try fixture.bridge.executeAction(
                    ActionRequest(
                        targetId: "@active_tab",
                        axtreeRev: readResp.axtreeRev,
                        action: .navigate,
                        nodeId: nil,
                        value: dangerousURL,
                        sourceOrigin: nil
                    )
                )
                Issue.record("Expected PrismError.DslStaticCheckFailed for \(dangerousURL)")
            } catch let error as PrismError {
                if case .DslStaticCheckFailed = error {
                    // Expected
                } else {
                    Issue.record("Expected DslStaticCheckFailed for \(dangerousURL), got \(error)")
                }
            }
        }

        // 5b. High-risk navigation routes (`/checkout`, `/delete-account`, `/wire-funds`) without surfaceMetadata -> UserRejectedRedAction, 0 CDP dispatch.
        for highRiskNavURL in [
            "https://shop.victim.test/checkout",
            "https://shop.victim.test/delete-account",
            "https://shop.victim.test/api?action=confirm-payment",
        ] {
            do {
                _ = try fixture.bridge.executeAction(
                    ActionRequest(
                        targetId: "@active_tab",
                        axtreeRev: readResp.axtreeRev,
                        action: .navigate,
                        nodeId: nil,
                        value: highRiskNavURL,
                        sourceOrigin: nil
                    )
                )
                Issue.record("Expected PrismError.UserRejectedRedAction for high-risk navigate URL \(highRiskNavURL)")
            } catch let error as PrismError {
                if case .UserRejectedRedAction = error {
                    // Expected
                } else {
                    Issue.record("Expected UserRejectedRedAction for \(highRiskNavURL), got \(error)")
                }
            }
        }

        // Zero CDP commands may have been dispatched by ANY rejected attack above!
        #expect(fixture.mainTransport.dispatched.count == dispatchedCountBeforeActions)

        // 6. Installing an approving native RedActionConfirmationPresenting receives the real prompt and succeeds with `.red`.
        final class ApprovingTestPresenter: RedActionConfirmationPresenting, @unchecked Sendable {
            private let lock = NSLock()
            private var captured: [RedActionPrompt] = []
            func presentConfirmation(for prompt: RedActionPrompt) -> Bool {
                lock.lock()
                captured.append(prompt)
                lock.unlock()
                return true
            }
            var prompts: [RedActionPrompt] {
                lock.lock()
                defer { lock.unlock() }
                return captured
            }
        }

        let approvingPresenter = ApprovingTestPresenter()
        fixture.bridge.setRedActionPresenter(approvingPresenter)

        let approvedResult = try fixture.bridge.executeAction(
            ActionRequest(
                targetId: "@active_tab",
                axtreeRev: readResp.axtreeRev,
                action: .click,
                nodeId: 1,
                value: "確認付款",
                sourceOrigin: "@sidepanel"
            ),
            visualPoint: CGPoint(x: 180, y: 240)
        )
        #expect(approvedResult.executed == true)
        #expect(approvedResult.evaluatedTier == .red)
        #expect(approvedResult.newAxtreeRev > readResp.axtreeRev)
        #expect(approvingPresenter.prompts.count == 1)
        #expect(approvingPresenter.prompts[0].isCrossOriginTaint == true)
        #expect(approvingPresenter.prompts[0].elementLabel == "確認付款")
    }

    @Test("ZeroAiPolicyEvaluator blocks trailing-dot, path-traversal, double-slash, percent-encoded, and malformed URL bypasses")
    func zeroAiNormalizationDefeatsBypassVectors() throws {
        let bypassVectors: [String] = [
            "HTTPS://CHASE.COM./login",
            "https://stripe.com/docs/../dashboard/payments",
            "https://stripe.com//dashboard/payments",
            "https://stripe.com/%64ashboard/payments",
            "https://bad host/login",
        ]

        for vectorURL in bypassVectors {
            let fixture = try DualTargetTestFixture(
                mainURL: vectorURL,
                mainTitle: "Bypass Probe"
            )
            defer { fixture.teardown() }

            do {
                _ = try fixture.bridge.readPage(
                    targetID: "@active_tab",
                    mode: .reader,
                    deltaSinceRev: nil,
                    maxTokens: 1024
                )
                Issue.record("Expected PrismError.ZeroAiDomain for bypass vector: \(vectorURL)")
            } catch let error as PrismError {
                if case .ZeroAiDomain = error {
                    // Expected
                } else {
                    Issue.record("Expected ZeroAiDomain for \(vectorURL), got \(error)")
                }
            }

            // 0 bytes read and 0 CDP commands dispatched.
            #expect(fixture.mainTransport.dispatched.isEmpty, "Zero CDP allowed for \(vectorURL)")
        }

        // Control: legitimate non-dashboard Stripe docs page remains readable.
        let safeFixture = try DualTargetTestFixture(
            mainURL: "https://stripe.com/docs/api",
            mainTitle: "Stripe API Docs"
        )
        defer { safeFixture.teardown() }
        let safeRead = try safeFixture.bridge.readPage(
            targetID: "@active_tab",
            mode: .reader,
            deltaSinceRev: nil,
            maxTokens: 1024
        )
        #expect(!safeRead.content.isEmpty)
    }

    @Test("highlightSourceExcerpt refuses Runtime.evaluate when target moves to Zero-AI domain or disables SidePanel Allow AI Read")
    func highlightSourceExcerptEnforcesLiveZeroAiAndSidePanelAiReadGate() throws {
        let fixture = try DualTargetTestFixture()
        defer { fixture.teardown() }

        let controller = AiReaderResearchController(bridge: fixture.bridge)
        let comparison = try controller.compareActiveTabAndSidePanel()
        #expect(comparison.citations.count >= 2)

        // 1. MainTab later navigates to a Zero-AI banking domain -> clicking stale [來源 1] must NOT dispatch Runtime.evaluate.
        fixture.mainSnapshot = DualTargetHostSnapshot(
            targetID: "tab-main-1",
            kind: .mainTab,
            url: "https://secure.chase.com/accounts",
            title: "Chase Online Banking",
            isActive: true,
            aiReadEnabled: true,
            isTornDown: false
        )
        let mainEvalCountBefore = fixture.mainTransport.dispatched.filter { $0.method == "Runtime.evaluate" }.count
        let navBlockedBank = try #require(controller.navigateToCitation(index: 1))
        #expect(navBlockedBank.highlightEvent.cdpDispatched == false)
        #expect(navBlockedBank.highlightEvent.cdpMessageID == -1)
        #expect(
            fixture.mainTransport.dispatched.filter { $0.method == "Runtime.evaluate" }.count == mainEvalCountBefore
        )

        // 2. SidePanel later disables `Allow AI Read` -> clicking stale [來源 2] must NOT dispatch Runtime.evaluate.
        _ = try fixture.coreService.controlSidepanel(
            command: .toggleAiRead,
            url: nil,
            aiReadEnabled: false
        )
        fixture.sideSnapshot = DualTargetHostSnapshot(
            targetID: DualTargetConstants.sidePanelTargetID,
            kind: .sidePanel,
            url: "https://notes.example.com/prism-review",
            title: "Prism Sprint 3 Review Notes",
            isActive: false,
            aiReadEnabled: false,
            isTornDown: false
        )
        let sideEvalCountBefore = fixture.sideTransport.dispatched.filter { $0.method == "Runtime.evaluate" }.count
        let navBlockedSide = try #require(controller.navigateToCitation(index: 2))
        #expect(navBlockedSide.highlightEvent.cdpDispatched == false)
        #expect(navBlockedSide.highlightEvent.cdpMessageID == -1)
        #expect(
            fixture.sideTransport.dispatched.filter { $0.method == "Runtime.evaluate" }.count == sideEvalCountBefore
        )
    }
}

// MARK: - BP-05 Test Support (Stub OraAI HTTP Transport & Multi-Tab Fixture)

private final class StubIntelligenceHTTPTransport: OraAIHTTPTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var capturedRequests: [URLRequest] = []
    private let jsonResponseBuilder: @Sendable (URLRequest) -> String
    private let streamChunksBuilder: @Sendable (URLRequest) -> [String]

    init(
        jsonResponse: @escaping @Sendable (URLRequest) -> String = { _ in
            #"{"model":"test-model","choices":[{"message":{"content":"OK"}}]}"#
        },
        streamChunks: @escaping @Sendable (URLRequest) -> [String] = { _ in
            ["測試", "串流", "結果"]
        }
    ) {
        self.jsonResponseBuilder = jsonResponse
        self.streamChunksBuilder = streamChunks
    }

    var requestCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return capturedRequests.count
    }

    var requests: [URLRequest] {
        lock.lock()
        defer { lock.unlock() }
        return capturedRequests
    }

    private func record(_ request: URLRequest) {
        lock.lock()
        capturedRequests.append(request)
        lock.unlock()
    }

    func data(for request: URLRequest) async throws -> OraAIHTTPResponse {
        record(request)
        let payload = jsonResponseBuilder(request)
        return OraAIHTTPResponse(
            statusCode: 200,
            contentType: "application/json",
            body: Data(payload.utf8)
        )
    }

    func stream(for request: URLRequest) -> AsyncThrowingStream<OraAIHTTPStreamEvent, Error> {
        record(request)
        let chunks = streamChunksBuilder(request)
        return AsyncThrowingStream { continuation in
            continuation.yield(.responseMeta(statusCode: 200, contentType: "text/event-stream"))
            for chunk in chunks {
                let encoded = (try? JSONSerialization.data(withJSONObject: [
                    "model": "test-model",
                    "choices": [["delta": ["content": chunk]]],
                ]))
                let line = "data: " + (encoded.flatMap { String(data: $0, encoding: .utf8) } ?? "{}")
                continuation.yield(.line(line))
            }
            continuation.yield(.line("data: [DONE]"))
            continuation.finish()
        }
    }
}

@MainActor
private func makeTestOraAIConfigStore() throws -> OraAIConfigStore {
    let keychain = PrismKeychainStore(backend: InMemoryTestKeychainBackend())
    let store = OraAIConfigStore(
        keychainStore: keychain,
        userDefaults: nil,
        notificationCenter: NotificationCenter()
    )
    store.setSelectedProvider(.openRouter, resetModelToDefault: true)
    try store.saveAPIKey("sk-or-test-bp05-secret", for: .openRouter)
    return store
}

// MARK: - BP-05 Test Suite

@Suite("BP-05: Selection Bar, Page Remodel, Cross-Tab Radar, Dark Pattern X-Ray & Video Timeline", .serialized)
@MainActor
struct NativeAIIntelligenceEnginesTests {
    // MARK: 1. Selection Action Bar

    @Test("SelectionActionBar streams 4 quick actions via OraAIClient, hands off to Ora AI, and blocks Zero-AI domains with 0 bytes")
    func selectionActionBarStreamsAndBlocksZeroAi() async throws {
        _ = NSApplication.shared
        let core = PrismCoreService(dataDir: ":memory:")
        let store = try makeTestOraAIConfigStore()
        let transport = StubIntelligenceHTTPTransport(
            streamChunks: { _ in ["這是", "精準翻譯", "結果。"] }
        )
        let client = OraAIClient(transport: transport)
        let controller = SelectionActionBarController(
            coreService: core,
            client: client,
            configStore: store
        )
        defer { controller.dismiss() }

        // 1. Zero-AI banking & path-traversal bypass URLs must NEVER show the bar or send any request.
        for blockedURL in [
            "https://secure.chase.com/accounts/checking",
            "HTTPS://CHASE.COM./login",
            "https://stripe.com/%64ashboard/payments",
        ] {
            let shown = controller.present(
                for: PageTextSelectionContext(
                    selectedText: "Account Balance $99,999",
                    url: blockedURL,
                    title: "Sensitive Page",
                    screenRect: CGRect(x: 300, y: 400, width: 140, height: 24)
                ),
                attachPanel: false
            )
            #expect(shown == false)
            #expect(controller.isVisible == false)
            #expect(controller.context == nil)
        }
        #expect(transport.requestCount == 0)

        // 2. Non-activating panel anchors above selection and clamps inside screen bounds.
        let clampedOrigin = SelectionActionBarController.computeAnchorOrigin(
            for: CGRect(x: 1380, y: 880, width: 100, height: 20),
            panelSize: SelectionActionBarController.compactBarSize,
            visibleFrame: CGRect(x: 0, y: 0, width: 1440, height: 900)
        )
        #expect(clampedOrigin.x + SelectionActionBarController.compactBarSize.width <= 1440)
        #expect(clampedOrigin.y < 880)

        // 3. Safe webpage shows non-activating floating panel and streams real OraAIClient output.
        let safeContext = PageTextSelectionContext(
            selectedText: "Swift 6 enforces compile-time data race safety.",
            url: "https://docs.example.com/swift6",
            title: "Swift 6 Guide",
            screenRect: CGRect(x: 300, y: 400, width: 220, height: 24)
        )
        #expect(controller.present(for: safeContext, attachPanel: true) == true)
        #expect(controller.isVisible == true)
        let panel = try #require(controller.floatingPanel)
        #expect(panel.canBecomeKey == false)
        #expect(panel.isReleasedWhenClosed == false)

        for action in SelectionActionKind.allCases {
            let output = try await controller.performAction(action)
            #expect(output == "這是精準翻譯結果。")
            #expect(controller.activeAction == action)
            #expect(controller.streamedOutput == "這是精準翻譯結果。")
        }
        #expect(transport.requestCount == SelectionActionKind.allCases.count)

        // 4. Continue in Ora AI hands off prompt + response and dismisses panel cleanly.
        var handedOffPrompt: String?
        var handedOffResponse: String?
        controller.onContinueInOraAI = { prompt, response in
            handedOffPrompt = prompt
            handedOffResponse = response
        }
        #expect(controller.continueInOraAI() == true)
        #expect(handedOffPrompt?.contains("Swift 6") == true)
        #expect(handedOffResponse == "這是精準翻譯結果。")
        #expect(controller.isVisible == false)
    }

    // MARK: 2. Generative Page Remodeling & Strict CSS Sanitizer

    @Test("PageRemodelingEngine sanitizes malicious CSS vectors, isolates remodel nodes, restores original, and blocks Zero-AI")
    func pageRemodelingPresetsSanitizerRestoreAndZeroAiBlock() async throws {
        // 1. CSS Sanitizer must reject every script/injection/exfiltration/Shields-tampering vector.
        let dangerousVectors: [String] = [
            "body { background: url(javascript:alert(1)); }",
            "body { width: expression(alert(1)); }",
            "body { width: ex/**/pression(alert(1)); }",
            "@import url('https://evil.example.com/steal.css'); body { color: red; }",
            "body { background-image: url(https://evil.example.com/pixel.png); }",
            "body { background: url(data:text/html,<script>1</script>); }",
            "body { behavior: url(xss.htc); }",
            "body { -moz-binding: url(xss.xml#xss); }",
            "body { color: red; }</style><script>alert(1)</script>",
            "body { background: \\6a avascript:alert(1); }",
            "[data-prism-cosmetic=\"1\"] { display: block !important; }",
            "[data-prism-ext-css] { display: none !important; }",
        ]
        for vector in dangerousVectors {
            let res = PageRemodelCSSSanitizer.sanitize(vector)
            #expect(res.isSafe == false, "Expected sanitizer to block vector: \(vector)")
            #expect(!res.rejectedReasons.isEmpty)
        }

        let safeCSS = try PageRemodelCSSSanitizer.validateOrThrow(
            "```css\narticle { max-width: 720px; line-height: 1.8; }\n```"
        )
        #expect(safeCSS.contains("max-width: 720px"))

        // 2. Built-in presets apply isolated `data-prism-remodel="1"` style and restore cleanly.
        let core = PrismCoreService(dataDir: ":memory:")
        let store = try makeTestOraAIConfigStore()
        let maliciousAI = StubIntelligenceHTTPTransport(jsonResponse: { _ in
            #"{"model":"test-model","choices":[{"message":{"content":"@import 'https://evil.test/x.css'; body { color: #000; }"}}]}"#
        })
        let engine = PageRemodelingEngine(
            coreService: core,
            client: OraAIClient(transport: maliciousAI),
            configStore: store
        )

        var appliedPayloads: [PageRemodelPayload] = []
        var clearCount = 0
        engine.onApplyRemodel = { _, payload in
            appliedPayloads.append(payload)
            return true
        }
        engine.onClearRemodel = { _, cleanupScript in
            #expect(cleanupScript.contains("data-prism-remodel"))
            clearCount += 1
            return true
        }

        for preset in [PageRemodelMode.cleanReader, .specComparisonCard, .hideDistractions] {
            let payload = try await engine.apply(
                mode: preset,
                url: "https://articles.example.com/deep-dive"
            )
            #expect(payload.applyScript.contains("data-prism-remodel"))
            #expect(!payload.applyScript.contains("data-prism-cosmetic"))
            #expect(!payload.applyScript.contains("data-prism-ext-css"))
            #expect(engine.activePayload() == payload)
        }
        #expect(appliedPayloads.count == 3)

        // One-click restore clears active state and invokes cleanup hook.
        #expect(try await engine.restoreOriginal() == true)
        #expect(engine.activePayload() == nil)
        #expect(clearCount == 1)

        // 3. Malicious AI-generated CSS must throw `unsafeGeneratedCSS` and NEVER invoke `onApplyRemodel`.
        let applyCountBeforeMalicious = appliedPayloads.count
        do {
            _ = try await engine.apply(
                mode: .customInstruction("讓頁面背景變深"),
                url: "https://articles.example.com/deep-dive"
            )
            Issue.record("Expected IntelligenceError.unsafeGeneratedCSS")
        } catch let err as IntelligenceError {
            if case .unsafeGeneratedCSS = err {
                // Expected
            } else {
                Issue.record("Expected unsafeGeneratedCSS, got \(err)")
            }
        }
        #expect(appliedPayloads.count == applyCountBeforeMalicious)

        // 4. Zero-AI domain strictly blocked before LLM or injection.
        let reqCountBeforeZeroAi = maliciousAI.requestCount
        do {
            _ = try await engine.apply(
                mode: .cleanReader,
                url: "https://www.cathaybk.com.tw/mybank/"
            )
            Issue.record("Expected IntelligenceError.zeroAiBlocked on Zero-AI bank page")
        } catch let err as IntelligenceError {
            if case .zeroAiBlocked = err {
                // Expected
            } else {
                Issue.record("Expected zeroAiBlocked, got \(err)")
            }
        }
        #expect(maliciousAI.requestCount == reqCountBeforeZeroAi)
    }

    // MARK: 3. Cross-Tab Contradiction Radar & Dark Pattern X-Ray

    @Test("CrossTabRadarEngine detects cross-tab price/fee/spec/date contradictions, skips Zero-AI tabs, and scans Dark Patterns")
    func crossTabRadarAndDarkPatternXRayVerification() async throws {
        let core = PrismCoreService(dataDir: ":memory:")
        let store = try makeTestOraAIConfigStore()
        let transport = StubIntelligenceHTTPTransport(jsonResponse: { _ in
            #"{"model":"test-model","choices":[{"message":{"content":"{\"summary\":\"A 商店總價較低且免運，但規格與 B 商店不同。\",\"findings\":[{\"topic\":\"退貨條款\",\"severity\":\"medium\",\"summary\":\"商店 A 支援 14 天退貨，商店 B 標註拆封不可退。\",\"tabIndices\":[1,2]}]}"}}]}"#
        })
        let engine = CrossTabRadarEngine(
            securityGate: IntelligenceSecurityGate(coreService: core),
            dispatcher: IntelligenceLLMDispatcher(client: OraAIClient(transport: transport), configStore: store)
        )

        let tabs: [TabDocumentSnapshot] = [
            TabDocumentSnapshot(
                targetID: "tab-shop-a",
                title: "商店 A - Prism Book",
                url: "https://shop-a.example.com/prism-book",
                content: """
                售價 NT$ 29,900
                全館免運費
                記憶體 16 GB RAM
                儲存容量 512 GB SSD
                早鳥優惠截止日期 2026-06-30
                """
            ),
            TabDocumentSnapshot(
                targetID: "tab-shop-b",
                title: "商店 B - Prism Book",
                url: "https://shop-b.example.com/prism-book",
                content: """
                特價 NT$ 34,900
                宅配運費 300 元另計
                記憶體 8 GB RAM
                儲存容量 512 GB SSD
                活動截止日期 2026-07-15
                """
            ),
            TabDocumentSnapshot(
                targetID: "tab-bank-secret",
                title: "國泰世華網銀",
                url: "https://www.cathaybk.com.tw/accounts/balance",
                content: "帳戶餘額 NT$ 8,888,888 SECRET_ACCOUNT_TOKEN"
            ),
        ]

        let radarReport = try await engine.analyzeTabs(tabs, useLLMDeepAnalysis: true)

        // Zero-AI banking tab must be strictly skipped (0 bytes analyzed or sent to LLM).
        #expect(radarReport.analyzedTabs.count == 2)
        #expect(radarReport.skippedZeroAiURLs == ["https://www.cathaybk.com.tw/accounts/balance"])
        let sentBody = transport.requests.first?.httpBody.flatMap { String(data: $0, encoding: .utf8) } ?? ""
        #expect(!sentBody.contains("SECRET_ACCOUNT_TOKEN"))

        // Deterministic extractor must catch price, shipping fee, RAM spec, and date discrepancies + LLM finding.
        let hasHighPriceConflict = radarReport.findings.contains { $0.category == .price && $0.severity == .high }
        let hasHighFeeConflict = radarReport.findings.contains { $0.category == .fee && $0.severity == .high }
        let hasHighSpecConflict = radarReport.findings.contains { $0.category == .spec && $0.severity == .high }
        let hasDateConflict = radarReport.findings.contains { $0.category == .date }
        let hasLLMReturnPolicyConflict = radarReport.findings.contains { $0.fromLLM && $0.topic == "退貨條款" }
        #expect(hasHighPriceConflict)
        #expect(hasHighFeeConflict)
        #expect(hasHighSpecConflict)
        #expect(hasDateConflict)
        #expect(hasLLMReturnPolicyConflict)

        // Clicking a `[分頁來源]` reference invokes `onFocusSource`.
        var focusedTargetID: String?
        engine.onFocusSource = { source in
            focusedTargetID = source.targetID
        }
        let firstSource = try #require(radarReport.findings.first?.sources.first)
        engine.focusSource(firstSource)
        #expect(focusedTargetID == firstSource.targetID)

        // Dark Pattern X-Ray detection across countdown, pre-checked add-on, auto-renewal, hidden fees & confirmshaming.
        let checkoutText = """
        限時倒數 00:04:59！優惠即將結束！
        訂閱方案到期自動續約，取消須致電客服辦理。
        結帳時另收服務費 NT$ 450 與處理費。
        不，我不想省錢，我寧願付原價。
        """
        let checkoutHTML = """
        <label><input type="checkbox" name="addon" checked> 加購 2 年延長保固與旅遊保險</label>
        """

        let xrayReport = try await engine.scanDarkPatterns(
            url: "https://checkout.example.com/cart",
            title: "結帳確認",
            textContent: checkoutText,
            htmlContent: checkoutHTML,
            useLLMDeepReview: false
        )
        let categories = Set(xrayReport.findings.map(\.category))
        #expect(categories.contains(.fakeCountdown))
        #expect(categories.contains(.precheckedAddon))
        #expect(categories.contains(.autoRenewalTrap))
        #expect(categories.contains(.hiddenFees))
        #expect(categories.contains(.confirmshaming))
        #expect(xrayReport.highlightScript.contains("data-prism-xray"))
        #expect(xrayReport.cleanupScript.contains("__prismXRayCleanup"))

        // Toggle X-Ray overlay on and off via callback.
        var overlayLog: [Bool] = []
        engine.onApplyXRayScript = { _, script, enabled in
            #expect(script.contains("data-prism-xray"))
            overlayLog.append(enabled)
            return true
        }
        #expect(try await engine.toggleXRayOverlay(enabled: true) == true)
        #expect(engine.xrayOverlayEnabledByTarget[DualTargetConstants.activeTabTargetID] == true)
        #expect(try await engine.toggleXRayOverlay(enabled: false) == true)
        #expect(engine.xrayOverlayEnabledByTarget[DualTargetConstants.activeTabTargetID] == false)
        #expect(overlayLog == [true, false])

        // Dark Pattern X-Ray must refuse Zero-AI domains.
        do {
            _ = try await engine.scanDarkPatterns(
                url: "https://vault.1password.com/items",
                title: "1Password Vault",
                textContent: "自動續約 限時倒數 00:01:00"
            )
            Issue.record("Expected IntelligenceError.zeroAiBlocked on 1Password")
        } catch let err as IntelligenceError {
            if case .zeroAiBlocked = err {
                // Expected
            } else {
                Issue.record("Expected zeroAiBlocked, got \(err)")
            }
        }
    }

    // MARK: 4. Silent Video Timeline Assistant

    @Test("VideoTimelineAssistant parses [MM:SS] & [H:MM:SS], seeks accurately, verifies claims, and enforces Zero-AI")
    func videoTimelineAssistantParsesSeeksVerifiesAndBlocksZeroAi() async throws {
        // 1. Timestamp parser accuracy.
        let parsed = VideoTimestampParser.parseTimestamps(
            in: "電池測試在 [01:25] 開始，價格討論位於 [12:08]，最終結論在 [1:02:15]。"
        )
        #expect(parsed.map(\.seconds) == [85.0, 728.0, 3735.0])
        #expect(VideoTimestampParser.formatTimestamp(85.0) == "[01:25]")
        #expect(VideoTimestampParser.formatTimestamp(3735.0) == "[1:02:15]")

        let core = PrismCoreService(dataDir: ":memory:")
        let store = try makeTestOraAIConfigStore()
        let transport = StubIntelligenceHTTPTransport(jsonResponse: { req in
            let body = req.httpBody.flatMap { String(data: $0, encoding: .utf8) } ?? ""
            if body.contains("待查核字幕片段") {
                return #"{"model":"test-model","choices":[{"message":{"content":"{\"summary\":\"完成 1 項數據查核\",\"items\":[{\"timestampSeconds\":140,\"claim\":\"續航比上一代提升 45%\",\"verdict\":\"待查證\",\"explanation\":\"需確認測試亮度與負載條件\"}]}"}}]}"#
            }
            return #"{"model":"test-model","choices":[{"message":{"content":"影片於 [02:20] 開始實測續航表現，並在 [05:10] 公布台灣售價。"}}]}"#
        })
        let assistant = VideoTimelineAssistant(
            coreService: core,
            client: OraAIClient(transport: transport),
            configStore: store
        )

        let video = VideoPageMetadata(
            url: "https://video.example.com/watch?v=prism101",
            title: "M4 筆電深度評測",
            durationSeconds: 600,
            currentSeconds: 12,
            chapters: [
                VideoChapter(title: "開箱外觀", startSeconds: 0),
                VideoChapter(title: "續航測試", startSeconds: 140),
                VideoChapter(title: "售價與購買建議", startSeconds: 310),
            ],
            captions: [
                VideoCaptionCue(startSeconds: 140, endSeconds: 155, text: "這次實測電池續航比上一代提升 45%，連續播放可達 18 小時。"),
                VideoCaptionCue(startSeconds: 310, endSeconds: 325, text: "台灣正式售價為 NT$ 39,900 起。"),
            ]
        )

        // 2. Ask via real OraAIClient and jump on clickable timestamp.
        let answer = try await assistant.ask(question: "哪裡提到續航與售價？", video: video, useLLM: true)
        #expect(answer.usedLLM == true)
        #expect(answer.timestamps.map(\.seconds) == [140.0, 310.0])

        var seekedSeconds: [Double] = []
        var seekScripts: [String] = []
        assistant.onSeekToSeconds = { sec in
            seekedSeconds.append(sec)
        }
        assistant.onExecuteSeekScript = { _, script in
            seekScripts.append(script)
            return true
        }

        assistant.seek(to: answer.timestamps[0])
        assistant.seek(to: 9999.0) // Must clamp to video duration (600s)
        #expect(seekedSeconds == [140.0, 600.0])
        #expect(assistant.lastSeekSeconds == 600.0)
        let seekScript = VideoTimestampParser.makeSeekScript(seconds: 140.0)
        #expect(seekScript.contains("target.currentTime"))

        // 3. One-click quantitative claim verification.
        let verification = try await assistant.verifyMentionedClaims(in: video)
        #expect(verification.items.count == 1)
        #expect(verification.items[0].timestampSeconds == 140.0)
        #expect(verification.items[0].verdict == "待查證")

        // 4. Zero-AI video URL is blocked with 0 LLM requests.
        let reqCountBeforeZeroAi = transport.requestCount
        let blockedVideo = VideoPageMetadata(
            url: "https://portal.mychart.org/video/visit",
            title: "Medical Telehealth Recording",
            captions: [VideoCaptionCue(startSeconds: 5, endSeconds: 10, text: "Blood pressure 120/80")]
        )
        #expect(assistant.updateVideoContext(blockedVideo) == false)
        do {
            _ = try await assistant.ask(question: "blood pressure", video: blockedVideo, useLLM: true)
            Issue.record("Expected IntelligenceError.zeroAiBlocked for MyChart medical video")
        } catch let err as IntelligenceError {
            if case .zeroAiBlocked = err {
                // Expected
            } else {
                Issue.record("Expected zeroAiBlocked, got \(err)")
            }
        }
        #expect(transport.requestCount == reqCountBeforeZeroAi)
    }

    // MARK: 5. Enhanced AiReaderResearchController Multi-Tab Grounded Q&A & Dashboard Mounting

    @Test("AiReaderResearchController answers across multiple tabs with clickable [來源 N] jumps while skipping Zero-AI tabs")
    func crossTabGroundedQAAndDashboardSafeMounting() async throws {
        _ = NSApplication.shared
        let fixture = try DualTargetTestFixture()
        defer { fixture.teardown() }

        let tab1 = DualTargetHostSnapshot(
            targetID: "tab-main-1",
            kind: .mainTab,
            url: "https://docs.example.com/swift6-guide",
            title: "Swift 6 Guide",
            isActive: true,
            aiReadEnabled: true,
            isTornDown: false
        )
        let tab2 = DualTargetHostSnapshot(
            targetID: "tab-main-2",
            kind: .mainTab,
            url: "https://bench.example.com/prism-perf",
            title: "Prism Benchmarks",
            isActive: false,
            aiReadEnabled: true,
            isTornDown: false
        )
        let bankTab = DualTargetHostSnapshot(
            targetID: "tab-bank-zeroai",
            kind: .mainTab,
            url: "https://secure.chase.com/accounts",
            title: "Chase Banking",
            isActive: false,
            aiReadEnabled: true,
            isTornDown: false
        )

        // Create a dedicated second `.mainTab` CEF host so both main tabs dispatch isolated CDP cleanly.
        let tab2Host: OpaquePointer = try #require(
            "tab-main-2".withCString { tid in
                "https://bench.example.com/prism-perf".withCString { urlPtr in
                    prism_cef_host_create(
                        PrismCefHostConfig(
                            target_kind: .mainTab,
                            target_id: tid,
                            initial_url: urlPtr,
                            width: 1200,
                            height: 800
                        )
                    )
                }
            }
        )
        let tab2Transport = MockCdpTransportBox(responder: { _, method, _ in
            switch method {
            case "DOMSnapshot.captureSnapshot":
                return (
                    true,
                    #"{"markdown":"Prism native AppKit shell boots in 180ms and keeps idle RAM under 90MB."}"#,
                    nil
                )
            default:
                return (true, #"{"highlighted":true,"pane":"mainTab2"}"#, nil)
            }
        })
        let tab2TransportPtr = Unmanaged.passRetained(tab2Transport).toOpaque()
        prism_cef_host_register_cdp_transport_callback(tab2Host, testCdpTransportCallback, tab2TransportPtr)

        var activated: [String] = []
        let multiProvider = ClosureDualTargetHostProvider(
            activeMainTab: { tab1 },
            sidePanel: { nil },
            allMainTabs: { [tab1, tab2, bankTab] },
            cefHostHandle: { targetID in
                if targetID == "tab-main-1" || targetID == "@active_tab" {
                    return fixture.mainHost
                }
                if targetID == "tab-main-2" {
                    return tab2Host
                }
                return nil
            },
            activateTarget: { targetID in
                activated.append(targetID)
                return true
            },
            readerMarkdownFallback: { targetID in
                switch targetID {
                case "tab-main-1", "@active_tab":
                    return "Swift 6 enforces compile-time data race safety with zero runtime lock overhead."
                case "tab-main-2":
                    return "Prism native AppKit shell boots in 180ms and keeps idle RAM under 90MB."
                default:
                    return "SHOULD_NEVER_BE_READ_BANK_SECRET"
                }
            }
        )

        let multiBridge = DualTargetCdpBridge(coreService: fixture.coreService, hostProvider: multiProvider)
        defer {
            multiBridge.detachHost(fixture.mainHost)
            multiBridge.detachHost(tab2Host)
            prism_cef_host_register_cdp_transport_callback(tab2Host, nil, nil)
            prism_cef_host_destroy(tab2Host)
            Unmanaged<MockCdpTransportBox>.fromOpaque(tab2TransportPtr).release()
        }
        let store = try makeTestOraAIConfigStore()
        let transport = StubIntelligenceHTTPTransport(jsonResponse: { _ in
            #"{"model":"test-model","choices":[{"message":{"content":"Swift 6 提供編譯期資料競爭安全 [來源 1]，同時原生 AppKit 啟動僅需 180ms [來源 2]。"}}]}"#
        })
        let controller = AiReaderResearchController(
            bridge: multiBridge,
            aiClient: OraAIClient(transport: transport),
            configStore: store
        )

        let report = try await controller.askAcrossTabs(
            question: "Swift 6 與啟動效能重點是什麼？",
            includeSidePanel: false,
            useLLM: true
        )
        #expect(report.kind == .crossTabQA)
        #expect(report.sources.count == 2)
        #expect(controller.skippedZeroAiURLs == ["https://secure.chase.com/accounts"])
        #expect(report.citations.count == 2)
        #expect(report.citations[0].targetId == "tab-main-1")
        #expect(report.citations[1].targetId == "tab-main-2")

        // Ensure Zero-AI bank tab bytes never reached the LLM prompt.
        let reqBody = transport.requests.first?.httpBody.flatMap { String(data: $0, encoding: .utf8) } ?? ""
        #expect(!reqBody.contains("SHOULD_NEVER_BE_READ_BANK_SECRET"))

        // Clicking [來源 2] activates tab-main-2 and dispatches real CDP Runtime.evaluate highlight.
        let nav = try #require(controller.navigateToCitation(index: 2))
        #expect(nav.targetActivated == true)
        #expect(activated.last == "tab-main-2")
        #expect(nav.citation.targetId == "tab-main-2")
        #expect(nav.highlightEvent.cdpDispatched == true)
        #expect(tab2Transport.dispatched.contains(where: { $0.method == "Runtime.evaluate" }))

        // Unified IntelligenceWorkspaceCoordinator + Dashboard + AiResearchPopoverView mount safely.
        let coordinator = IntelligenceWorkspaceCoordinator(
            bridge: multiBridge,
            researchController: controller,
            aiClient: OraAIClient(transport: transport),
            configStore: store
        )
        let safeHosting = IntelligenceWorkspaceCoordinator.makeSafeHostingView(coordinator: coordinator)
        #expect(safeHosting.intrinsicContentSize.width == NSView.noIntrinsicMetric)
        #expect(safeHosting.intrinsicContentSize.height == NSView.noIntrinsicMetric)

        let popoverHost = NSHostingController(rootView: AiResearchPopoverView(coordinator: coordinator))
        #expect(popoverHost.view.frame.size.width >= 0)
    }
}
