import AppKit
import Foundation
import os
import PrismCoreService

// MARK: - Live Action Step & Telemetry Models

/// One atomic step driven by `LiveActionAgentCoordinator` against `DualTargetCdpBridge`.
public struct LiveActionStep: Sendable, Equatable {
    public let targetID: String
    public let action: ActionKind
    public let nodeID: UInt32?
    public let value: String?
    public let sourceOrigin: String?
    public let summary: String
    public let cursorPoint: CGPoint?
    public let highlightRect: CGRect?
    public let stepDelayMilliseconds: UInt64

    public init(
        targetID: String = DualTargetConstants.activeTabTargetID,
        action: ActionKind,
        nodeID: UInt32? = nil,
        value: String? = nil,
        sourceOrigin: String? = nil,
        summary: String,
        cursorPoint: CGPoint? = nil,
        highlightRect: CGRect? = nil,
        stepDelayMilliseconds: UInt64 = 0
    ) {
        self.targetID = targetID
        self.action = action
        self.nodeID = nodeID
        self.value = value
        self.sourceOrigin = sourceOrigin
        self.summary = summary
        self.cursorPoint = cursorPoint
        self.highlightRect = highlightRect
        self.stepDelayMilliseconds = stepDelayMilliseconds
    }
}

/// Real monotonic-clock measurement of a hardware `Esc` agent takeover.
public struct HardwareEscTakeoverMetrics: Sendable, Equatable {
    public let triggeredAtUptimeNanos: UInt64
    public let abortedAtUptimeNanos: UInt64
    public let abortDurationMilliseconds: Double
    public let cancelledActiveRun: Bool
    public let overlayClearedImmediately: Bool

    /// Non-negotiable PRD §2 / AGENTS.md §3.2 invariant: must abort strictly under 100ms.
    public var metSlaUnder100ms: Bool {
        abortDurationMilliseconds < 100.0
    }

    public init(
        triggeredAtUptimeNanos: UInt64,
        abortedAtUptimeNanos: UInt64,
        cancelledActiveRun: Bool,
        overlayClearedImmediately: Bool
    ) {
        self.triggeredAtUptimeNanos = triggeredAtUptimeNanos
        self.abortedAtUptimeNanos = abortedAtUptimeNanos
        let deltaNanos = abortedAtUptimeNanos >= triggeredAtUptimeNanos
            ? (abortedAtUptimeNanos - triggeredAtUptimeNanos)
            : 0
        self.abortDurationMilliseconds = Double(deltaNanos) / 1_000_000.0
        self.cancelledActiveRun = cancelledActiveRun
        self.overlayClearedImmediately = overlayClearedImmediately
    }
}

public enum LiveActionRunOutcome: Sendable, Equatable {
    case completed(results: [ActionResult])
    case cancelledByHardwareEsc(metrics: HardwareEscTakeoverMetrics, completedResults: [ActionResult])
}

public enum LiveActionRunState: Sendable, Equatable {
    case idle
    case running(stepIndex: Int, totalSteps: Int, summary: String)
    case completed(stepCount: Int)
    case cancelled(abortDurationMs: Double)
    case failed(message: String)
}

// MARK: - Lock-Free/Unfair-Lock Atomic Cancellation Box (macOS 14+ & Swift 6 Sendable)

private final class AtomicRunCancellationBox: @unchecked Sendable {
    private struct State {
        var activeRunID: UInt64 = 0
        var isRunning: Bool = false
        var isCancelled: Bool = false
        var escTriggeredAtNanos: UInt64?
    }

    private let lock = OSAllocatedUnfairLock<State>(initialState: State())

    func beginNewRun() -> UInt64 {
        lock.withLock { state in
            state.activeRunID &+= 1
            state.isRunning = true
            state.isCancelled = false
            state.escTriggeredAtNanos = nil
            return state.activeRunID
        }
    }

    func markCancelled(atUptimeNanos now: UInt64) -> Bool {
        lock.withLock { state in
            let wasRunning = state.isRunning
            state.isCancelled = true
            if state.escTriggeredAtNanos == nil {
                state.escTriggeredAtNanos = now
            }
            return wasRunning
        }
    }

    func isCancelled(forRunID runID: UInt64) -> Bool {
        lock.withLock { state in
            state.isCancelled || state.activeRunID != runID
        }
    }

    func escTriggeredNanos() -> UInt64? {
        lock.withLock { $0.escTriggeredAtNanos }
    }

    func finishRun(runID: UInt64) {
        lock.withLock { state in
            if state.activeRunID == runID {
                state.isRunning = false
            }
        }
    }
}

// MARK: - LiveActionAgentCoordinator

/// Coordinates multi-step Live Action sequences and Browser Action DSL scripts across
/// `DualTargetCdpBridge` / `PrismCoreService`, updates `LiveActionOverlayView` on each step,
/// and enforces the non-negotiable `< 100ms` hardware `Esc` takeover invariant.
@MainActor
public final class LiveActionAgentCoordinator: ObservableObject {
    /// macOS Carbon virtual key code for the hardware Escape key (`kVK_Escape`).
    public static let escapeKeyCode: UInt16 = 53

    public let coreService: PrismCoreService
    public let cdpBridge: DualTargetCdpBridge
    public weak var overlayView: LiveActionOverlayView?

    @Published public private(set) var runState: LiveActionRunState = .idle
    @Published public private(set) var isRunning: Bool = false
    @Published public private(set) var completedStepCount: Int = 0
    @Published public private(set) var lastTakeoverMetrics: HardwareEscTakeoverMetrics?

    private let cancellationBox = AtomicRunCancellationBox()
    private var activeTask: Task<LiveActionRunOutcome, Error>?
    private var activeRunID: UInt64 = 0

    /// Optional callback invoked when a run finishes or is aborted via hardware `Esc`.
    public var onRunFinished: ((LiveActionRunState) -> Void)?

    public init(
        coreService: PrismCoreService,
        cdpBridge: DualTargetCdpBridge,
        overlayView: LiveActionOverlayView? = nil
    ) {
        self.coreService = coreService
        self.cdpBridge = cdpBridge
        self.overlayView = overlayView
    }

    // MARK: - Hardware Esc 100ms Takeover

    /// Handles an AppKit `NSEvent` key press; returns `true` and triggers immediate takeover on `Esc` (`keyCode == 53`).
    @discardableResult
    public func handleKeyEvent(_ event: NSEvent) -> Bool {
        guard event.keyCode == Self.escapeKeyCode else {
            return false
        }
        triggerHardwareEscTakeover()
        return true
    }

    /// Emergency `< 100ms` Hardware Takeover (`Esc`):
    /// 1. Synchronously flips the atomic cancellation flag and timestamps `uptimeNanoseconds`.
    /// 2. Immediately calls `PrismCoreService.cancelActiveAgent()` to abort Rust DSL/agent loops.
    /// 3. Cancels any active Swift `Task`.
    /// 4. Immediately hides and clears `LiveActionOverlayView`, restoring clean user control.
    @discardableResult
    public func triggerHardwareEscTakeover() -> HardwareEscTakeoverMetrics {
        let escPressedNanos = DispatchTime.now().uptimeNanoseconds

        // 1. Atomic cancel flag (O(1) synchronous)
        let hadActiveRun = cancellationBox.markCancelled(atUptimeNanos: escPressedNanos)

        // 2. Real Rust CancellationController abort (interrupts `wait` & DSL steps < 10ms)
        coreService.cancelActiveAgent()

        // 3. Cancel active Swift structured task immediately
        activeTask?.cancel()

        // 4. Immediately hide and clear the visual overlay (0 animation latency)
        overlayView?.dismissImmediately()
        let overlayCleared = (overlayView == nil) || (overlayView?.isOverlayActive == false && overlayView?.isHidden == true)

        let immediateDoneNanos = DispatchTime.now().uptimeNanoseconds
        let immediateMetrics = HardwareEscTakeoverMetrics(
            triggeredAtUptimeNanos: escPressedNanos,
            abortedAtUptimeNanos: immediateDoneNanos,
            cancelledActiveRun: hadActiveRun,
            overlayClearedImmediately: overlayCleared
        )

        if !hadActiveRun {
            lastTakeoverMetrics = immediateMetrics
            runState = .cancelled(abortDurationMs: immediateMetrics.abortDurationMilliseconds)
        }

        return immediateMetrics
    }

    // MARK: - Multi-Step Action Loop Execution

    /// Starts a multi-step action sequence in an interruptible background `Task` managed by this coordinator.
    @discardableResult
    public func startActionSequence(_ steps: [LiveActionStep]) -> Task<LiveActionRunOutcome, Error> {
        let task = Task { @MainActor [weak self] in
            guard let self else {
                throw PrismError.InternalError(message: "LiveActionAgentCoordinator deallocated")
            }
            return try await self.runActionSequence(steps)
        }
        activeTask = task
        return task
    }

    /// Drives a multi-step action sequence through `DualTargetCdpBridge.executeAction`,
    /// updating `LiveActionOverlayView` before every step and enforcing both step budgets and
    /// instant `Esc` cancellation.
    @discardableResult
    public func runActionSequence(_ steps: [LiveActionStep]) async throws -> LiveActionRunOutcome {
        let maxBudget = Int(coreService.getSecurityPolicy().maxAgentSteps)
        if steps.count > maxBudget {
            runState = .failed(message: "Step budget exceeded (\(steps.count) > \(maxBudget))")
            throw PrismError.StepBudgetExceeded(
                message: "Requested \(steps.count) steps, exceeding security policy limit \(maxBudget)"
            )
        }

        let runID = cancellationBox.beginNewRun()
        activeRunID = runID
        isRunning = true
        completedStepCount = 0

        var results: [ActionResult] = []
        results.reserveCapacity(steps.count)

        defer {
            cancellationBox.finishRun(runID: runID)
            if activeRunID == runID {
                isRunning = false
                activeTask = nil
            }
        }

        guard !steps.isEmpty else {
            overlayView?.dismiss(animated: false)
            runState = .completed(stepCount: 0)
            onRunFinished?(runState)
            return .completed(results: [])
        }

        var latestRevByTarget: [String: UInt64] = [:]

        for (index, step) in steps.enumerated() {
            if isCancelled(runID: runID) {
                return finalizeCancelledOutcome(completedResults: results)
            }

            let stepNumber = index + 1
            runState = .running(stepIndex: stepNumber, totalSteps: steps.count, summary: step.summary)
            overlayView?.presentStep(
                stepIndex: stepNumber,
                totalSteps: steps.count,
                summary: step.summary,
                cursorPoint: step.cursorPoint,
                highlightRect: step.highlightRect,
                targetLabel: step.targetID,
                animated: true
            )

            do {
                let currentRev: UInt64
                if let cached = latestRevByTarget[step.targetID] {
                    currentRev = cached
                } else {
                    let readResp = try cdpBridge.readPage(
                        targetID: step.targetID,
                        mode: .axTree,
                        deltaSinceRev: nil,
                        maxTokens: 1024
                    )
                    currentRev = readResp.axtreeRev
                }

                if isCancelled(runID: runID) {
                    return finalizeCancelledOutcome(completedResults: results)
                }

                let actionReq = ActionRequest(
                    targetId: step.targetID,
                    axtreeRev: currentRev,
                    action: step.action,
                    nodeId: step.nodeID,
                    value: step.value,
                    sourceOrigin: step.sourceOrigin
                )
                let result = try cdpBridge.executeAction(actionReq, visualPoint: step.cursorPoint)
                latestRevByTarget[step.targetID] = result.newAxtreeRev
                results.append(result)
                completedStepCount = results.count
            } catch {
                if isCancelled(runID: runID) {
                    return finalizeCancelledOutcome(completedResults: results)
                }
                overlayView?.dismissImmediately()
                runState = .failed(message: "\(error)")
                onRunFinished?(runState)
                throw error
            }

            if step.stepDelayMilliseconds > 0 {
                let cancelledDuringDelay = await interruptibleStepDelay(
                    milliseconds: step.stepDelayMilliseconds,
                    runID: runID
                )
                if cancelledDuringDelay {
                    return finalizeCancelledOutcome(completedResults: results)
                }
            }
        }

        overlayView?.dismiss(animated: true)
        runState = .completed(stepCount: results.count)
        onRunFinished?(runState)
        return .completed(results: results)
    }

    // MARK: - Browser Action DSL Execution (Off-Main-Thread with Rust Esc Cancellation)

    /// Launches a Browser Action DSL script in a tracked Swift `Task` so the caller can invoke
    /// `triggerHardwareEscTakeover()` concurrently while Rust executes (e.g. during `wait`).
    @discardableResult
    public func startDslScript(
        _ dslSource: String,
        maxSteps: UInt8 = 15,
        summary: String = "執行 Browser Action DSL",
        cursorPoint: CGPoint? = nil,
        highlightRect: CGRect? = nil
    ) -> Task<LiveActionRunOutcome, Error> {
        let task = Task { @MainActor [weak self] in
            guard let self else {
                throw PrismError.InternalError(message: "LiveActionAgentCoordinator deallocated")
            }
            return try await self.runDslScript(
                dslSource,
                maxSteps: maxSteps,
                summary: summary,
                cursorPoint: cursorPoint,
                highlightRect: highlightRect
            )
        }
        activeTask = task
        return task
    }

    /// Executes `dslSource` on a background queue via real Rust `PrismCoreService.runDsl`,
    /// keeping the main thread 100% responsive so pressing `Esc` cancels Rust within `< 100ms`.
    @discardableResult
    public func runDslScript(
        _ dslSource: String,
        maxSteps: UInt8 = 15,
        summary: String = "執行 Browser Action DSL",
        cursorPoint: CGPoint? = nil,
        highlightRect: CGRect? = nil
    ) async throws -> LiveActionRunOutcome {
        let runID = cancellationBox.beginNewRun()
        activeRunID = runID
        isRunning = true
        completedStepCount = 0

        defer {
            cancellationBox.finishRun(runID: runID)
            if activeRunID == runID {
                isRunning = false
                activeTask = nil
            }
        }

        runState = .running(stepIndex: 1, totalSteps: max(Int(maxSteps), 1), summary: summary)
        overlayView?.presentStep(
            stepIndex: 1,
            totalSteps: max(Int(maxSteps), 1),
            summary: summary,
            cursorPoint: cursorPoint,
            highlightRect: highlightRect,
            targetLabel: "DSL",
            animated: true
        )

        if isCancelled(runID: runID) {
            return finalizeCancelledOutcome(completedResults: [])
        }

        let service = coreService
        let cancelBox = cancellationBox

        do {
            let dslResults: [ActionResult] = try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    if cancelBox.isCancelled(forRunID: runID) {
                        continuation.resume(
                            throwing: PrismError.InternalError(message: "Cancelled before Rust DSL start")
                        )
                        return
                    }
                    do {
                        let output = try service.runDsl(source: dslSource, maxSteps: maxSteps)
                        continuation.resume(returning: output)
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
            }

            if isCancelled(runID: runID) {
                return finalizeCancelledOutcome(completedResults: dslResults)
            }

            completedStepCount = dslResults.count
            overlayView?.dismiss(animated: true)
            runState = .completed(stepCount: dslResults.count)
            onRunFinished?(runState)
            return .completed(results: dslResults)
        } catch {
            if isCancelled(runID: runID) {
                return finalizeCancelledOutcome(completedResults: [])
            }
            overlayView?.dismissImmediately()
            runState = .failed(message: "\(error)")
            onRunFinished?(runState)
            throw error
        }
    }

    // MARK: - Internal Cancellation Helpers

    private func isCancelled(runID: UInt64) -> Bool {
        Task.isCancelled || cancellationBox.isCancelled(forRunID: runID)
    }

    private func interruptibleStepDelay(milliseconds: UInt64, runID: UInt64) async -> Bool {
        if isCancelled(runID: runID) {
            return true
        }
        let nanos = milliseconds.multipliedReportingOverflow(by: 1_000_000).partialValue
        do {
            try await Task.sleep(nanoseconds: nanos)
        } catch {
            return true
        }
        return isCancelled(runID: runID)
    }

    private func finalizeCancelledOutcome(completedResults: [ActionResult]) -> LiveActionRunOutcome {
        let abortedAtNanos = DispatchTime.now().uptimeNanoseconds
        let triggeredAtNanos = cancellationBox.escTriggeredNanos() ?? abortedAtNanos

        overlayView?.dismissImmediately()
        let overlayCleared = (overlayView == nil) || (overlayView?.isOverlayActive == false && overlayView?.isHidden == true)

        let metrics = HardwareEscTakeoverMetrics(
            triggeredAtUptimeNanos: triggeredAtNanos,
            abortedAtUptimeNanos: abortedAtNanos,
            cancelledActiveRun: true,
            overlayClearedImmediately: overlayCleared
        )
        lastTakeoverMetrics = metrics
        runState = .cancelled(abortDurationMs: metrics.abortDurationMilliseconds)
        onRunFinished?(runState)
        return .cancelledByHardwareEsc(metrics: metrics, completedResults: completedResults)
    }
}
