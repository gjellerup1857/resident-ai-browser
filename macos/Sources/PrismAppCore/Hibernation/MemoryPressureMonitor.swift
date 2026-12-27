import Dispatch
import Foundation
import os

/// macOS system memory pressure severity handled by Project Prism's tab hibernation engine.
public enum MemoryPressureLevel: String, Sendable, Equatable, Codable {
    case warning
    case critical
}

/// Abstraction over macOS memory pressure signals so production code listens to the real
/// kernel `DispatchSourceMemoryPressure` while unit tests can inject deterministic pressure events.
public protocol MemoryPressureObserving: AnyObject, Sendable {
    var isMonitoring: Bool { get }
    func start(onPressure: @escaping @Sendable (MemoryPressureLevel) -> Void)
    func stop()
}

/// Real macOS kernel memory pressure monitor built on `DispatchSource.makeMemoryPressureSource`.
///
/// Lifecycle invariants:
/// - Always resumes immediately on creation and cancels cleanly in `stop()` and `deinit`,
///   guaranteeing zero `DispatchSource` leaks or suspended-deallocation crashes.
/// - Thread-safe via `OSAllocatedUnfairLock` so `start()` / `stop()` may be called from any thread.
public final class SystemMemoryPressureMonitor: MemoryPressureObserving, @unchecked Sendable {
    private struct State {
        var source: (any DispatchSourceMemoryPressure)?
    }

    private let queue: DispatchQueue
    private let state = OSAllocatedUnfairLock<State>(initialState: State(source: nil))

    public var isMonitoring: Bool {
        state.withLock { $0.source != nil }
    }

    public init(
        queue: DispatchQueue = DispatchQueue(
            label: "com.projectprism.browser.memoryPressureMonitor",
            qos: .utility
        )
    ) {
        self.queue = queue
    }

    public func start(onPressure: @escaping @Sendable (MemoryPressureLevel) -> Void) {
        let newSource = DispatchSource.makeMemoryPressureSource(
            eventMask: [.warning, .critical],
            queue: queue
        )

        newSource.setEventHandler { [weak newSource] in
            guard let activeSource = newSource else { return }
            let event = activeSource.data
            if event.contains(.critical) {
                onPressure(.critical)
            } else if event.contains(.warning) {
                onPressure(.warning)
            }
        }

        let previousSource: (any DispatchSourceMemoryPressure)? = state.withLock { current in
            let old = current.source
            current.source = newSource
            return old
        }

        if let previousSource {
            previousSource.setEventHandler {}
            previousSource.cancel()
        }

        newSource.resume()
    }

    public func stop() {
        let activeSource: (any DispatchSourceMemoryPressure)? = state.withLock { current in
            let old = current.source
            current.source = nil
            return old
        }

        if let activeSource {
            activeSource.setEventHandler {}
            activeSource.cancel()
        }
    }

    deinit {
        stop()
    }
}

/// Deterministic test double conforming to `MemoryPressureObserving` for simulating
/// `.warning` and `.critical` macOS memory pressure events without kernel pressure injection.
public final class StubMemoryPressureMonitor: MemoryPressureObserving, @unchecked Sendable {
    private struct State {
        var handler: (@Sendable (MemoryPressureLevel) -> Void)?
        var startCount: Int = 0
        var stopCount: Int = 0
    }

    private let state = OSAllocatedUnfairLock<State>(initialState: State())

    public var isMonitoring: Bool {
        state.withLock { $0.handler != nil }
    }

    public var startCount: Int {
        state.withLock { $0.startCount }
    }

    public var stopCount: Int {
        state.withLock { $0.stopCount }
    }

    public init() {}

    public func start(onPressure: @escaping @Sendable (MemoryPressureLevel) -> Void) {
        state.withLock { current in
            current.handler = onPressure
            current.startCount += 1
        }
    }

    public func stop() {
        state.withLock { current in
            if current.handler != nil {
                current.handler = nil
                current.stopCount += 1
            }
        }
    }

    /// Fires a synthetic memory pressure event to the currently registered handler.
    public func emit(_ level: MemoryPressureLevel) {
        let handler = state.withLock { $0.handler }
        handler?(level)
    }
}
