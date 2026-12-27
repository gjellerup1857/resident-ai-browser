import AppKit
import Foundation
import os
import PrismCoreBindings
import PrismCoreService

/// Immutable audit snapshot captured for every Red-tier confirmation invocation.
public struct RedActionAuditRecord: Sendable, Equatable {
    public let prompt: RedActionPrompt
    public let decision: RedActionDecision
    public let approved: Bool
    public let invokedOnMainThread: Bool
    public let panelLevelRawValue: Int
    public let panelIsFloating: Bool
    public let panelHidesOnDeactivate: Bool
    public let panelBecomesKeyOnlyIfNeeded: Bool
    public let panelCollectionBehaviorRawValue: UInt
    public let taintBannerVisible: Bool
    public let timestamp: Date

    public init(
        prompt: RedActionPrompt,
        decision: RedActionDecision,
        approved: Bool,
        invokedOnMainThread: Bool,
        panelLevelRawValue: Int,
        panelIsFloating: Bool,
        panelHidesOnDeactivate: Bool,
        panelBecomesKeyOnlyIfNeeded: Bool,
        panelCollectionBehaviorRawValue: UInt,
        taintBannerVisible: Bool,
        timestamp: Date
    ) {
        self.prompt = prompt
        self.decision = decision
        self.approved = approved
        self.invokedOnMainThread = invokedOnMainThread
        self.panelLevelRawValue = panelLevelRawValue
        self.panelIsFloating = panelIsFloating
        self.panelHidesOnDeactivate = panelHidesOnDeactivate
        self.panelBecomesKeyOnlyIfNeeded = panelBecomesKeyOnlyIfNeeded
        self.panelCollectionBehaviorRawValue = panelCollectionBehaviorRawValue
        self.taintBannerVisible = taintBannerVisible
        self.timestamp = timestamp
    }
}

/// Strategy for driving the real `RedActionConfirmationPanel` once constructed on `@MainActor`.
public enum RedActionDecisionDriver: Sendable {
    /// Production default: presents the real AppKit `RedActionConfirmationPanel` modally via
    /// `NSApplication.shared.runModal(for:)` with a fail-closed timeout guard in `.modalPanel` mode.
    case nativeModalPanel

    /// Automated / headless AppKit driver: constructs the real `RedActionConfirmationPanel` on
    /// `@MainActor` and invokes the closure to inspect real `NSPanel` attributes and drive real
    /// user inputs (button click, Return, Esc, close). Returning `nil` leaves the panel unresolved
    /// so the presenter's real fail-closed timeout path runs to completion.
    case scripted(@MainActor @Sendable (RedActionConfirmationPanel) -> RedActionDecision?)

    /// Simulates clicking the native "拒絕並中止" button on the real `NSPanel`.
    public static var clickDeny: RedActionDecisionDriver {
        .scripted { panel in
            panel.denyButton.performClick(nil)
            return panel.resolvedDecision
        }
    }

    /// Simulates explicitly clicking the native "允許本次操作" button on the real `NSPanel`.
    public static var clickAllow: RedActionDecisionDriver {
        .scripted { panel in
            panel.allowButton.performClick(nil)
            return panel.resolvedDecision
        }
    }

    /// Simulates pressing the default `Return` key on the real `NSPanel` (must deny).
    public static var pressReturnKey: RedActionDecisionDriver {
        .scripted { panel in
            if let event = NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: panel.windowNumber,
                context: nil,
                characters: "\r",
                charactersIgnoringModifiers: "\r",
                isARepeat: false,
                keyCode: 36
            ) {
                _ = panel.performKeyEquivalent(with: event)
            } else {
                panel.denyButton.performClick(nil)
            }
            return panel.resolvedDecision
        }
    }

    /// Simulates pressing `Esc` on the real `NSPanel` (must cancel & deny).
    public static var pressEscapeKey: RedActionDecisionDriver {
        .scripted { panel in
            panel.cancelOperation(nil)
            return panel.resolvedDecision
        }
    }

    /// Simulates closing the `NSPanel` via its window close control (must deny).
    public static var closeWindow: RedActionDecisionDriver {
        .scripted { panel in
            panel.simulateUserWindowClose()
            return panel.resolvedDecision
        }
    }

    /// Leaves the panel unanswered so the presenter exercises its real fail-closed timeout path.
    public static var hangForTimeout: RedActionDecisionDriver {
        .scripted { _ in
            nil
        }
    }
}

/// Snapshot of real AppKit `RedActionConfirmationPanel` security properties captured on `@MainActor`.
private struct PanelInspectionSnapshot: Sendable {
    let levelRawValue: Int
    let isFloating: Bool
    let hidesOnDeactivate: Bool
    let becomesKeyOnlyIfNeeded: Bool
    let collectionBehaviorRawValue: UInt
    let taintBannerVisible: Bool

    @MainActor
    static func capture(from panel: RedActionConfirmationPanel) -> PanelInspectionSnapshot {
        PanelInspectionSnapshot(
            levelRawValue: panel.level.rawValue,
            isFloating: panel.isFloatingPanel,
            hidesOnDeactivate: panel.hidesOnDeactivate,
            becomesKeyOnlyIfNeeded: panel.becomesKeyOnlyIfNeeded,
            collectionBehaviorRawValue: panel.collectionBehavior.rawValue,
            taintBannerVisible: panel.isTaintBannerVisible
        )
    }

    static let unbuilt = PanelInspectionSnapshot(
        levelRawValue: NSWindow.Level.modalPanel.rawValue,
        isFloating: false,
        hidesOnDeactivate: true,
        becomesKeyOnlyIfNeeded: true,
        collectionBehaviorRawValue: 0,
        taintBannerVisible: false
    )
}

/// Thread-safe one-shot decision latch bridging a background Rust UniFFI callback thread
/// with the `@MainActor` AppKit UI thread without deadlocks or ghost windows.
private final class ThreadSafeDecisionLatch: Sendable {
    private struct State {
        var decision: RedActionDecision?
        var snapshot: PanelInspectionSnapshot?
    }

    private let stateLock = OSAllocatedUnfairLock(initialState: State())
    private let semaphore = DispatchSemaphore(value: 0)

    var isResolved: Bool {
        stateLock.withLock { $0.decision != nil }
    }

    func recordSnapshot(_ snapshot: PanelInspectionSnapshot) {
        stateLock.withLock { state in
            if state.snapshot == nil {
                state.snapshot = snapshot
            }
        }
    }

    @discardableResult
    func tryResolve(_ decision: RedActionDecision, snapshot: PanelInspectionSnapshot? = nil) -> Bool {
        let didResolve = stateLock.withLock { state -> Bool in
            if let snapshot, state.snapshot == nil {
                state.snapshot = snapshot
            }
            guard state.decision == nil else {
                return false
            }
            state.decision = decision
            return true
        }
        if didResolve {
            semaphore.signal()
        }
        return didResolve
    }

    func wait(timeout: TimeInterval) -> (decision: RedActionDecision, snapshot: PanelInspectionSnapshot) {
        let waitResult = semaphore.wait(timeout: .now() + timeout)
        if waitResult == .timedOut {
            _ = tryResolve(.timedOut)
        }
        return stateLock.withLock { state in
            (
                decision: state.decision ?? .failClosedError,
                snapshot: state.snapshot ?? .unbuilt
            )
        }
    }
}

/// Main-actor holder so a timed-out background wait can safely dismiss an active panel on `@MainActor`.
@MainActor
private final class MainActorPanelHolder {
    var panel: RedActionConfirmationPanel?

    func dismissForTimeout() {
        panel?.triggerTimeout()
        panel = nil
    }
}

/// Deadlock-free, fail-closed presenter implementing `RedActionConfirmationPresenting`
/// and bridging synchronous Rust `PrismEngine` `NativeSecurityUiCallback` invocations
/// onto `@MainActor` native AppKit `RedActionConfirmationPanel`.
public final class RedActionConfirmationPresenter: RedActionConfirmationPresenting, Sendable {
    public static let defaultTimeout: TimeInterval = 60.0
    public static let minTimeout: TimeInterval = 0.01
    public static let maxTimeout: TimeInterval = 300.0

    private struct MutableState {
        var timeout: TimeInterval
        var driver: RedActionDecisionDriver
        var recordedPrompts: [RedActionPrompt] = []
        var auditRecords: [RedActionAuditRecord] = []
    }

    private let stateLock: OSAllocatedUnfairLock<MutableState>
    /// Serializes background-thread presentations so at most one background AppKit
    /// `NSApplication.shared.runModal(for:)` session is active at any time, preventing
    /// nested `runModal` corruption when multiple background Rust/MCP threads trigger
    /// Red-action prompts concurrently. NEVER acquired on the main thread (zero deadlock).
    private let backgroundPresentationLock = NSLock()

    /// Creates a presenter with a fail-closed timeout (default 60s) and decision driver
    /// (default `.nativeModalPanel`).
    public init(
        timeout: TimeInterval = RedActionConfirmationPresenter.defaultTimeout,
        driver: RedActionDecisionDriver = .nativeModalPanel
    ) {
        let sanitizedTimeout = Self.sanitizeTimeout(timeout)
        self.stateLock = OSAllocatedUnfairLock(
            initialState: MutableState(timeout: sanitizedTimeout, driver: driver)
        )
    }

    public var timeout: TimeInterval {
        stateLock.withLock { $0.timeout }
    }

    /// Chronological list of every `RedActionPrompt` presented through this presenter.
    public var recordedPrompts: [RedActionPrompt] {
        stateLock.withLock { $0.recordedPrompts }
    }

    /// Full immutable audit trail of all confirmation outcomes and captured `NSPanel` properties.
    public var auditRecords: [RedActionAuditRecord] {
        stateLock.withLock { $0.auditRecords }
    }

    /// Most recent confirmation outcome, if any.
    public var lastOutcome: RedActionAuditRecord? {
        stateLock.withLock { $0.auditRecords.last }
    }

    public func setDriver(_ driver: RedActionDecisionDriver) {
        stateLock.withLock { $0.driver = driver }
    }

    public func setTimeout(_ timeout: TimeInterval) {
        let sanitized = Self.sanitizeTimeout(timeout)
        stateLock.withLock { $0.timeout = sanitized }
    }

    public func clearHistory() {
        stateLock.withLock {
            $0.recordedPrompts.removeAll()
            $0.auditRecords.removeAll()
        }
    }

    /// Returns a `@Sendable` handler compatible with `PrismCoreService.setRedActionPromptHandler(_:)`.
    public func makePromptHandler() -> PrismRedActionPromptHandler {
        { [self] prompt in
            self.presentConfirmation(for: prompt)
        }
    }

    /// Wires this unforgeable native `NSPanel` presenter directly into `PrismCoreService`.
    public func attach(to coreService: PrismCoreService) {
        coreService.setRedActionPromptHandler(makePromptHandler())
    }

    // MARK: - `RedActionConfirmationPresenting`

    /// Synchronously presents the unforgeable AppKit `RedActionConfirmationPanel` and returns
    /// `true` ONLY if the human explicitly clicked "允許本次操作".
    ///
    /// - Deadlock-free on BOTH background threads (Rust UniFFI callback threads) and main thread:
    ///   - On background threads: dispatches panel construction/presentation onto `@MainActor`
    ///     and awaits a bounded `DispatchSemaphore(timeout:)`; timeouts immediately fail-closed
    ///     (`false`) and dismiss any active panel on `@MainActor`.
    ///   - On the main thread: executes directly via `MainActor.assumeIsolated` without ever
    ///     blocking the main thread on a semaphore waiting for itself.
    public func presentConfirmation(for prompt: RedActionPrompt) -> Bool {
        let (activeTimeout, activeDriver) = stateLock.withLock { ($0.timeout, $0.driver) }
        let invokedOnMainThread = Thread.isMainThread

        let outcome: (decision: RedActionDecision, snapshot: PanelInspectionSnapshot)
        if invokedOnMainThread {
            outcome = MainActor.assumeIsolated {
                Self.presentSynchronouslyOnMainActor(
                    prompt: prompt,
                    driver: activeDriver,
                    timeout: activeTimeout
                )
            }
        } else {
            backgroundPresentationLock.lock()
            defer { backgroundPresentationLock.unlock() }
            outcome = Self.presentFromBackgroundThread(
                prompt: prompt,
                driver: activeDriver,
                timeout: activeTimeout
            )
        }

        // Non-negotiable fail-closed invariant: only `.approvedByUser` can ever return `true`.
        let approved = outcome.decision.isApproved
        let record = RedActionAuditRecord(
            prompt: prompt,
            decision: outcome.decision,
            approved: approved,
            invokedOnMainThread: invokedOnMainThread,
            panelLevelRawValue: outcome.snapshot.levelRawValue,
            panelIsFloating: outcome.snapshot.isFloating,
            panelHidesOnDeactivate: outcome.snapshot.hidesOnDeactivate,
            panelBecomesKeyOnlyIfNeeded: outcome.snapshot.becomesKeyOnlyIfNeeded,
            panelCollectionBehaviorRawValue: outcome.snapshot.collectionBehaviorRawValue,
            taintBannerVisible: outcome.snapshot.taintBannerVisible,
            timestamp: Date()
        )

        stateLock.withLock { state in
            state.recordedPrompts.append(prompt)
            state.auditRecords.append(record)
        }

        return approved
    }

    // MARK: - Main-Thread & Cross-Thread Execution Engines

    private static func presentFromBackgroundThread(
        prompt: RedActionPrompt,
        driver: RedActionDecisionDriver,
        timeout: TimeInterval
    ) -> (decision: RedActionDecision, snapshot: PanelInspectionSnapshot) {
        let latch = ThreadSafeDecisionLatch()
        // Holder is created and accessed exclusively on `@MainActor`.
        final class SendableHolderBox: @unchecked Sendable {
            var holder: MainActorPanelHolder?
        }
        let holderBox = SendableHolderBox()

        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                // Prevent ghost panels if the background wait already timed out under heavy load.
                guard !latch.isResolved else {
                    return
                }
                _ = NSApplication.shared

                let panel = RedActionConfirmationPanel(prompt: prompt)
                let snapshot = PanelInspectionSnapshot.capture(from: panel)
                latch.recordSnapshot(snapshot)

                let holder = MainActorPanelHolder()
                holder.panel = panel
                holderBox.holder = holder

                panel.onDecision = { decision in
                    holder.panel = nil
                    latch.tryResolve(decision, snapshot: snapshot)
                }

                switch driver {
                case .nativeModalPanel:
                    let decision = Self.runNativeModalPanel(panel, timeout: timeout)
                    holder.panel = nil
                    latch.tryResolve(decision, snapshot: snapshot)

                case .scripted(let script):
                    if let decision = script(panel) ?? panel.resolvedDecision {
                        holder.panel = nil
                        panel.orderOut(nil)
                        panel.close()
                        latch.tryResolve(decision, snapshot: snapshot)
                    }
                    // When `script` returns `nil` without resolving the panel, leave `latch`
                    // unsigned so the background thread exercises the real fail-closed timeout.
                }
            }
        }

        let result = latch.wait(timeout: timeout)
        if result.decision == .timedOut {
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    holderBox.holder?.dismissForTimeout()
                    holderBox.holder = nil
                }
            }
        }
        return result
    }

    @MainActor
    private static func presentSynchronouslyOnMainActor(
        prompt: RedActionPrompt,
        driver: RedActionDecisionDriver,
        timeout: TimeInterval
    ) -> (decision: RedActionDecision, snapshot: PanelInspectionSnapshot) {
        _ = NSApplication.shared

        let panel = RedActionConfirmationPanel(prompt: prompt)
        let snapshot = PanelInspectionSnapshot.capture(from: panel)

        switch driver {
        case .nativeModalPanel:
            let decision = runNativeModalPanel(panel, timeout: timeout)
            return (decision, snapshot)

        case .scripted(let script):
            if let decision = script(panel) ?? panel.resolvedDecision {
                panel.orderOut(nil)
                panel.close()
                return (decision, snapshot)
            }

            // Script intentionally left panel unanswered: wait on the main RunLoop up to
            // `timeout` without deadlocking, then fail-closed with `.timedOut`.
            let deadline = Date().addingTimeInterval(timeout)
            while panel.resolvedDecision == nil && Date() < deadline {
                RunLoop.current.run(mode: .default, before: min(deadline, Date().addingTimeInterval(0.01)))
            }
            if let resolved = panel.resolvedDecision {
                panel.orderOut(nil)
                panel.close()
                return (resolved, snapshot)
            }
            panel.triggerTimeout()
            return (panel.resolvedDecision ?? .timedOut, snapshot)
        }
    }

    @MainActor
    private static func runNativeModalPanel(
        _ panel: RedActionConfirmationPanel,
        timeout: TimeInterval
    ) -> RedActionDecision {
        let app = NSApplication.shared
        // Re-assert unforgeable modal panel level immediately before presentation.
        panel.level = .modalPanel
        panel.center()
        panel.makeKeyAndOrderFront(nil)
        if app.activationPolicy() != .prohibited {
            app.activate(ignoringOtherApps: true)
        }

        // Schedule timeout timer in BOTH `.common` and `.modalPanel` RunLoop modes so it fires
        // reliably while `NSApplication.shared.runModal(for:)` spins the modal event loop.
        let timer = Timer(timeInterval: timeout, repeats: false) { [weak panel] _ in
            MainActor.assumeIsolated {
                panel?.triggerTimeout()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        RunLoop.main.add(timer, forMode: .modalPanel)
        defer {
            timer.invalidate()
            panel.orderOut(nil)
        }

        panel.isModalLoopActive = true
        _ = app.runModal(for: panel)
        panel.isModalLoopActive = false

        return panel.resolvedDecision ?? .failClosedError
    }

    private static func sanitizeTimeout(_ raw: TimeInterval) -> TimeInterval {
        guard raw.isFinite else {
            return defaultTimeout
        }
        return min(max(raw, minTimeout), maxTimeout)
    }
}
