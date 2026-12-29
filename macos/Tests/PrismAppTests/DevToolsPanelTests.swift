import AppKit
import Foundation
import PrismAppCore
import Testing

@Suite("Embedded DevTools Dock Panel Tests", .serialized)
@MainActor
struct DevToolsPanelTests {
    // MARK: - Spy Bridge

    @MainActor
    private final class SpyDevToolsBridge {
        struct OpenCall {
            let containerView: NSView
            let rect: CGRect
            let inspectPoint: CGPoint?
        }

        var openShouldSucceed: Bool = true
        var openCalls: [OpenCall] = []
        var resizeCalls: [CGSize] = []
        var closeCallCount: Int = 0
        var focusedPanels: [DevToolsInitialPanel] = []

        func makeBridge() -> DevToolsHostBridge {
            DevToolsHostBridge(
                openEmbeddedDevTools: { [weak self] containerView, rect, inspectPoint in
                    guard let self else { return false }
                    self.openCalls.append(
                        OpenCall(containerView: containerView, rect: rect, inspectPoint: inspectPoint)
                    )
                    return self.openShouldSucceed
                },
                resizeEmbeddedDevTools: { [weak self] size in
                    self?.resizeCalls.append(size)
                },
                closeEmbeddedDevTools: { [weak self] in
                    self?.closeCallCount += 1
                },
                focusPanel: { [weak self] panel in
                    self?.focusedPanels.append(panel)
                }
            )
        }
    }

    // MARK: - 1. Open / Toggle / Inspect Coordinate & Initial Panel Forwarding

    @Test("Open, toggle, right-click inspectPoint, and initialPanel forward cleanly through DevToolsHostBridge")
    func openToggleInspectPointAndInitialPanel() throws {
        _ = NSApplication.shared
        let spy = SpyDevToolsBridge()
        let controller = DevToolsPanelController(hostBridge: spy.makeBridge())
        defer { controller.close() }

        var openEvents: [Bool] = []
        var layoutChangeCount = 0
        controller.onOpenStateChanged = { openEvents.append($0) }
        controller.onLayoutDidChange = { layoutChangeCount += 1 }

        // Default closed state: right dock default (480pt), hidden container, 0pt thickness.
        #expect(controller.isOpen == false)
        #expect(controller.dockMode == .right)
        #expect(controller.dockedRightWidth == 480)
        #expect(controller.dockedBottomHeight == 320)
        #expect(controller.preferredDockedThickness == 0)
        #expect(controller.containerView.isHidden == true)

        // Right-click "Inspect" opens DevTools with exact inspectPoint and focuses Elements.
        let inspectPoint = CGPoint(x: 214, y: 388)
        let opened = controller.open(inspectPoint: inspectPoint, initialPanel: .elements)
        #expect(opened == true)
        #expect(controller.isOpen == true)
        #expect(controller.lastInspectPoint == inspectPoint)
        #expect(controller.lastInitialPanel == .elements)
        #expect(controller.preferredDockedThickness == 480)
        #expect(controller.containerView.isHidden == false)
        #expect(openEvents == [true])
        #expect(layoutChangeCount == 1)

        #expect(spy.openCalls.count == 1)
        let firstCall = try #require(spy.openCalls.first)
        #expect(firstCall.containerView === controller.devToolsHostContainerView)
        #expect(firstCall.rect.width > 0)
        #expect(firstCall.rect.height > 0)
        #expect(firstCall.inspectPoint == inspectPoint)
        #expect(spy.focusedPanels == [.elements])

        // Re-inspecting another element while already open passes the new coordinates & panel without firing duplicate open events.
        let secondPoint = CGPoint(x: 512, y: 120)
        let reopened = controller.open(inspectPoint: secondPoint, initialPanel: .network)
        #expect(reopened == true)
        #expect(spy.openCalls.count == 2)
        #expect(spy.openCalls.last?.inspectPoint == secondPoint)
        #expect(spy.focusedPanels == [.elements, .network])
        #expect(openEvents == [true])

        // Toggle closes when open, then opens with requested initialPanel when closed.
        controller.toggle()
        #expect(controller.isOpen == false)
        #expect(controller.preferredDockedThickness == 0)
        #expect(controller.containerView.isHidden == true)
        #expect(spy.closeCallCount == 1)
        #expect(openEvents == [true, false])

        controller.toggle(initialPanel: .console)
        #expect(controller.isOpen == true)
        #expect(controller.lastInitialPanel == .console)
        #expect(spy.focusedPanels.last == .console)
        #expect(openEvents == [true, false, true])

        // Failed initial open rolls back cleanly without leaving the panel open.
        controller.close()
        spy.openShouldSucceed = false
        let failedOpen = controller.open(inspectPoint: CGPoint(x: 10, y: 20), initialPanel: .sources)
        #expect(failedOpen == false)
        #expect(controller.isOpen == false)
        #expect(controller.containerView.isHidden == true)
    }

    // MARK: - 2. Three Dock Modes (.right / .bottom / .undocked) & Non-Released Standalone NSWindow

    @Test("Switching between .right, .bottom, and .undocked updates layout, standalone NSWindow lifecycle, and isReleasedWhenClosed == false")
    func threeDockModeTransitionsAndUndockedWindow() throws {
        _ = NSApplication.shared
        let spy = SpyDevToolsBridge()
        let controller = DevToolsPanelController(hostBridge: spy.makeBridge())
        defer { controller.close() }

        var dockHistory: [DevToolsDockMode] = []
        var layoutChanges = 0
        controller.onDockModeChanged = { dockHistory.append($0) }
        controller.onLayoutDidChange = { layoutChanges += 1 }

        // Start open in default `.right` mode.
        #expect(controller.open(initialPanel: .elements) == true)
        #expect(controller.dockMode == .right)
        #expect(controller.dividerView.orientation == .vertical)
        #expect(controller.preferredDockedThickness == 480)
        #expect(controller.undockedWindow == nil)

        // Switch to `.bottom` mode via header control button.
        #expect(controller.dockBottomButton.sendAction(controller.dockBottomButton.action, to: controller.dockBottomButton.target) == true)
        #expect(controller.dockMode == .bottom)
        #expect(controller.dividerView.orientation == .horizontal)
        #expect(controller.preferredDockedThickness == 320)
        #expect(controller.containerView.isHidden == false)
        #expect(controller.undockedWindow == nil)
        #expect(dockHistory == [.bottom])

        // Switch to `.undocked` mode -> creates native NSWindow with `isReleasedWhenClosed == false`.
        #expect(controller.undockButton.sendAction(controller.undockButton.action, to: controller.undockButton.target) == true)
        #expect(controller.dockMode == .undocked)
        #expect(controller.preferredDockedThickness == 0)
        #expect(controller.containerView.isHidden == true)
        #expect(dockHistory == [.bottom, .undocked])

        let undockedWindow = try #require(controller.undockedWindow)
        #expect(undockedWindow.isReleasedWhenClosed == false)
        #expect(undockedWindow.isOpaque == true)
        #expect(controller.devToolsHostContainerView.window === undockedWindow)
        #expect(spy.resizeCalls.isEmpty == false)

        // Switch back to `.right` mode -> closes & releases standalone window, reattaches inline.
        #expect(controller.dockRightButton.sendAction(controller.dockRightButton.action, to: controller.dockRightButton.target) == true)
        #expect(controller.dockMode == .right)
        #expect(controller.undockedWindow == nil)
        #expect(controller.containerView.isHidden == false)
        #expect(controller.preferredDockedThickness == 480)
        #expect(controller.devToolsHostContainerView.isDescendant(of: controller.containerView) == true)
        #expect(dockHistory == [.bottom, .undocked, .right])
        #expect(layoutChanges >= 4)

        // Switching to `.undocked` and closing via close button releases window and invokes closeEmbeddedDevTools once.
        controller.setDockMode(.undocked)
        #expect(controller.undockedWindow != nil)
        #expect(controller.undockedWindow?.isReleasedWhenClosed == false)

        #expect(controller.closeButton.sendAction(controller.closeButton.action, to: controller.closeButton.target) == true)
        #expect(controller.isOpen == false)
        #expect(controller.undockedWindow == nil)
        #expect(spy.closeCallCount == 1)

        // Calling close() again is idempotent (no duplicate CEF teardown calls).
        controller.close()
        #expect(spy.closeCallCount == 1)
    }

    // MARK: - 3. Drag Divider Clamping Boundaries (320...960pt / 200...560pt)

    @Test("Dragging the 6pt divider clamps right width to 320...960pt and bottom height to 200...560pt and notifies onLayoutDidChange")
    func dragDividerClampsWidthAndHeightBoundaries() {
        _ = NSApplication.shared
        let spy = SpyDevToolsBridge()
        let controller = DevToolsPanelController(hostBridge: spy.makeBridge())
        defer { controller.close() }

        var layoutChangeCount = 0
        controller.onLayoutDidChange = { layoutChangeCount += 1 }

        #expect(controller.open() == true)
        layoutChangeCount = 0

        // Right mode (default 480pt): dragging left (negative deltaX) widens, dragging right narrows.
        controller.dividerView.simulateDrag(delta: -120) // 480 - (-120) = 600
        #expect(controller.dockedRightWidth == 600)
        #expect(controller.preferredDockedThickness == 600)
        #expect(layoutChangeCount == 1)

        // Exceed upper bound -> clamped to 960pt.
        controller.dividerView.simulateDrag(delta: -800)
        #expect(controller.dockedRightWidth == 960)
        #expect(controller.preferredDockedThickness == 960)

        // Exceed lower bound -> clamped to 320pt.
        controller.dividerView.simulateDrag(delta: 900)
        #expect(controller.dockedRightWidth == 320)
        #expect(controller.preferredDockedThickness == 320)

        // Direct API handles non-finite inputs safely.
        controller.setDockedRightWidth(.nan)
        #expect(controller.dockedRightWidth == DevToolsPanelMetrics.defaultRightWidth)

        // Switch to bottom mode (default 320pt): dragging up (positive deltaY) raises height, dragging down lowers it.
        controller.setDockMode(.bottom)
        layoutChangeCount = 0

        controller.dividerView.simulateDrag(delta: 80) // 320 + 80 = 400
        #expect(controller.dockedBottomHeight == 400)
        #expect(controller.preferredDockedThickness == 400)
        #expect(layoutChangeCount == 1)

        // Exceed upper bound -> clamped to 560pt.
        controller.dividerView.simulateDrag(delta: 500)
        #expect(controller.dockedBottomHeight == 560)
        #expect(controller.preferredDockedThickness == 560)

        // Exceed lower bound -> clamped to 200pt.
        controller.dividerView.simulateDrag(delta: -600)
        #expect(controller.dockedBottomHeight == 200)
        #expect(controller.preferredDockedThickness == 200)

        // Direct API handles non-finite inputs safely.
        controller.setDockedBottomHeight(.infinity)
        #expect(controller.dockedBottomHeight == DevToolsPanelMetrics.defaultBottomHeight)
    }

    // MARK: - 4. Opaque CEF Host Invariant (Zero NSVisualEffectView) & Device Toolbar Toggle

    @Test("devToolsHostContainerView is strictly opaque with allowsVibrancy == false, zero NSVisualEffectView ancestors, and device toolbar toggle works")
    func opaqueHostZeroVisualEffectAndDeviceToolbarToggle() {
        _ = NSApplication.shared
        let spy = SpyDevToolsBridge()
        let controller = DevToolsPanelController(hostBridge: spy.makeBridge())
        defer { controller.close() }

        #expect(controller.open() == true)

        // Opaque & vibrancy invariants on CEF DevTools container.
        #expect(controller.devToolsHostContainerView.isOpaque == true)
        #expect(controller.devToolsHostContainerView.allowsVibrancy == false)
        #expect(controller.containerView.isOpaque == true)
        #expect(controller.containerView.allowsVibrancy == false)

        // Walk entire view hierarchy inside containerView: zero NSVisualEffectView allowed.
        var stack: [NSView] = [controller.containerView]
        while let current = stack.popLast() {
            #expect(
                (current is NSVisualEffectView) == false,
                "DevTools hierarchy must never use NSVisualEffectView (\(type(of: current)))"
            )
            stack.append(contentsOf: current.subviews)
        }

        // Verify same zero-NSVisualEffectView invariant in undocked standalone NSWindow.
        controller.setDockMode(.undocked)
        if let undockedRoot = controller.undockedWindow?.contentView {
            var windowStack: [NSView] = [undockedRoot]
            while let current = windowStack.popLast() {
                #expect((current is NSVisualEffectView) == false)
                windowStack.append(contentsOf: current.subviews)
            }
        }

        // Device toolbar (`⌘⇧M`) button toggle synchronizes state and callback, and resets cleanly on close.
        #expect(controller.deviceToolbarButton.accessibilityIdentifier() == "prism.devtools.deviceToolbarButton")
        #expect(controller.deviceToolbarButton.accessibilityTitle() == "行動裝置工具列 (⌘⇧M)")
        #expect(controller.dockRightButton.accessibilityIdentifier() == "prism.devtools.dockRightButton")
        #expect(controller.dockRightButton.accessibilityTitle() == "停靠於右側")
        #expect(controller.dockBottomButton.accessibilityIdentifier() == "prism.devtools.dockBottomButton")
        #expect(controller.dockBottomButton.accessibilityTitle() == "停靠於底部")
        #expect(controller.undockButton.accessibilityIdentifier() == "prism.devtools.undockButton")
        #expect(controller.undockButton.accessibilityTitle() == "取消停靠至獨立視窗")
        #expect(controller.closeButton.accessibilityIdentifier() == "prism.devtools.closeButton")
        #expect(controller.closeButton.accessibilityTitle() == "關閉開發人員工具")
        #expect(controller.undockedWindow?.identifier?.rawValue == "com.projectprism.devtools.undocked-window")

        var toggledStates: [Bool] = []
        controller.onDeviceToolbarToggled = { toggledStates.append($0) }

        #expect(controller.isDeviceToolbarActive == false)
        #expect(controller.deviceToolbarButton.sendAction(controller.deviceToolbarButton.action, to: controller.deviceToolbarButton.target) == true)
        #expect(controller.isDeviceToolbarActive == true)
        #expect(toggledStates == [true])

        controller.setDeviceToolbarActive(false)
        #expect(controller.isDeviceToolbarActive == false)
        #expect(toggledStates == [true, false])

        // Re-enable then close DevTools -> automatically deactivates device toolbar.
        controller.setDeviceToolbarActive(true)
        #expect(controller.isDeviceToolbarActive == true)
        controller.close()
        #expect(controller.isDeviceToolbarActive == false)
        #expect(toggledStates == [true, false, true, false])
    }

    // MARK: - 5. Zero-Leak Deinit Teardown (Docked & Undocked)

    @Test("Deallocating an open undocked DevToolsPanelController releases its NSWindow and calls closeEmbeddedDevTools without leaking")
    func deinitReleasesUndockedWindowAndCallsCloseEmbeddedDevTools() {
        _ = NSApplication.shared
        let spy = SpyDevToolsBridge()
        weak var weakWindow: NSWindow?
        weak var weakController: DevToolsPanelController?

        autoreleasepool {
            let transient = DevToolsPanelController(
                hostBridge: spy.makeBridge(),
                initialDockMode: .undocked
            )
            weakController = transient
            #expect(transient.open(initialPanel: .memory) == true)
            weakWindow = transient.undockedWindow
            #expect(weakWindow != nil)
            #expect(weakWindow?.isReleasedWhenClosed == false)
            // Deliberately drop without calling `close()` to verify zero-leak `deinit`.
        }

        #expect(weakController == nil)
        #expect(spy.closeCallCount == 1)
        #expect(weakWindow?.isVisible != true)
    }

    // MARK: - 6. All Enum Cases & Resize Dispatch

    @Test("DevToolsDockMode and DevToolsInitialPanel expose all required cases and handleHostResize dispatches updated dimensions")
    func enumCompletenessAndHostResizeDispatch() {
        _ = NSApplication.shared
        #expect(DevToolsDockMode.allCases == [.right, .bottom, .undocked])
        #expect(
            DevToolsInitialPanel.allCases == [
                .elements,
                .console,
                .network,
                .sources,
                .performance,
                .memory,
            ]
        )

        let spy = SpyDevToolsBridge()
        let controller = DevToolsPanelController(hostBridge: spy.makeBridge())
        defer { controller.close() }

        // handleHostResize while closed must be a no-op.
        controller.handleHostResize()
        #expect(spy.resizeCalls.isEmpty == true)

        // Mount inside a real NSWindow content view to verify AutoLayout frame resolution.
        let hostWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1200, height: 760),
            styleMask: [.titled, .resizable],
            backing: .buffered,
            defer: false
        )
        hostWindow.isReleasedWhenClosed = false
        defer {
            controller.close()
            hostWindow.delegate = nil
            hostWindow.makeFirstResponder(nil)
            hostWindow.orderOut(nil)
            hostWindow.contentView = nil
            hostWindow.close()
        }
        guard let windowContent = hostWindow.contentView else {
            Issue.record("Expected NSWindow contentView")
            return
        }
        windowContent.addSubview(controller.containerView)
        NSLayoutConstraint.activate([
            controller.containerView.topAnchor.constraint(equalTo: windowContent.topAnchor),
            controller.containerView.bottomAnchor.constraint(equalTo: windowContent.bottomAnchor),
            controller.containerView.trailingAnchor.constraint(equalTo: windowContent.trailingAnchor),
        ])

        #expect(controller.open(initialPanel: .performance) == true)
        windowContent.layoutSubtreeIfNeeded()
        #expect(controller.containerView.frame.width == 480)
        #expect(controller.headerBarView.frame.height == DevToolsPanelMetrics.headerHeight)
        #expect(controller.dividerView.frame.width == DevToolsPanelMetrics.dividerThickness)

        let beforeResizeCount = spy.resizeCalls.count
        controller.handleHostResize()
        #expect(spy.resizeCalls.count == beforeResizeCount + 1)
        if let lastSize = spy.resizeCalls.last {
            #expect(lastSize.width == 480 - DevToolsPanelMetrics.dividerThickness)
            #expect(lastSize.height == 760 - DevToolsPanelMetrics.headerHeight - 1)
        }
    }
}
