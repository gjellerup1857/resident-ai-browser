import AppKit
import CefBridge
import Foundation
import os

/// Configuration governing Project Prism's stateful tab hibernation scheduler.
public struct HibernationConfiguration: Equatable, Sendable {
    /// Default PRD idle timeout: 15 minutes (900 seconds).
    public static let defaultIdleTimeoutSeconds: TimeInterval = 900.0
    public static let defaultCheckIntervalSeconds: TimeInterval = 30.0
    public static let minimumIdleTimeoutSeconds: TimeInterval = 60.0
    public static let maximumIdleTimeoutSeconds: TimeInterval = 7200.0

    public var isEnabled: Bool
    public var idleTimeoutSeconds: TimeInterval
    public var checkIntervalSeconds: TimeInterval
    public var warningEvictionCount: Int
    public var captureThumbnails: Bool

    public init(
        isEnabled: Bool = true,
        idleTimeoutSeconds: TimeInterval = HibernationConfiguration.defaultIdleTimeoutSeconds,
        checkIntervalSeconds: TimeInterval = HibernationConfiguration.defaultCheckIntervalSeconds,
        warningEvictionCount: Int = 1,
        captureThumbnails: Bool = true
    ) {
        self.isEnabled = isEnabled
        self.idleTimeoutSeconds = max(0, idleTimeoutSeconds)
        self.checkIntervalSeconds = max(1, checkIntervalSeconds)
        self.warningEvictionCount = max(1, warningEvictionCount)
        self.captureThumbnails = captureThumbnails
    }
}

/// Telemetry returned when waking a hibernated tab back into a live CEF host.
public struct HibernationWakeResult: Sendable, Equatable {
    public let tabId: UUID
    public let record: HibernatedTabRecord?
    public let elapsedMs: Double

    public init(tabId: UUID, record: HibernatedTabRecord?, elapsedMs: Double) {
        self.tabId = tabId
        self.record = record
        self.elapsedMs = elapsedMs
    }
}

/// Minimal `@MainActor` contract implemented by `TabItem` (and test tabs) for stateful hibernation.
@MainActor
public protocol HibernatableTab: AnyObject {
    var id: UUID { get }
    var url: String { get }
    var title: String { get }
    var isHibernated: Bool { get }
    var lastActiveAt: Date { get }
    var cefHost: OpaquePointer? { get }
    var hostView: NSView? { get }

    /// Releases the underlying `PrismCefHostHandle` and associated C callback contexts after
    /// Hook 4 (`prism_cef_host_teardown_webcontents`) has captured and torn down WebContents.
    func releaseCefHostForHibernation()

    /// Marks the tab hibernated with its captured non-sensitive snapshot metadata.
    func markHibernated(record: HibernatedTabRecord)

    /// Reconstructs a live `PrismCefHostHandle`, navigates to `record.url`, restores
    /// `(scrollX, scrollY)` and `nonSensitiveFormJson`, and marks the tab active/awake.
    func restoreCefHostFromHibernation(record: HibernatedTabRecord)

    /// When `true` (e.g. a tab actively controlled by an AI agent in the background),
    /// the hibernation coordinator MUST NOT evict this tab on idle timeout or memory pressure.
    var isProtectedFromHibernation: Bool { get }
}

public extension HibernatableTab {
    var isProtectedFromHibernation: Bool { false }
}

/// Data source & lifecycle observer implemented by `TabManager` for window-scoped hibernation.
@MainActor
public protocol HibernationTabSource: AnyObject {
    var hibernatableTabs: [any HibernatableTab] { get }
    var activeHibernatableTabID: UUID? { get }
    func hibernationCoordinator(
        _ coordinator: TabHibernationCoordinator,
        didHibernateTabWithID tabId: UUID,
        record: HibernatedTabRecord
    )
    func hibernationCoordinator(
        _ coordinator: TabHibernationCoordinator,
        didWakeTabWithID tabId: UUID,
        result: HibernationWakeResult
    )
}

/// Non-isolated owner for `DispatchSourceTimer` and memory-pressure teardown so `deinit` is 100% Swift 6 safe.
private final class MonitoringLifecycleBox: @unchecked Sendable {
    private let lock = NSLock()
    private var timer: (any DispatchSourceTimer)?
    private let monitor: any MemoryPressureObserving
    private var monitoring = false

    init(monitor: any MemoryPressureObserving) {
        self.monitor = monitor
    }

    var isMonitoring: Bool {
        lock.lock()
        defer { lock.unlock() }
        return monitoring
    }

    func setActive(timer newTimer: (any DispatchSourceTimer)?) {
        lock.lock()
        let previous = timer
        timer = newTimer
        monitoring = true
        lock.unlock()

        if let previous {
            previous.setEventHandler {}
            previous.cancel()
        }
    }

    func stopAll() {
        lock.lock()
        let previous = timer
        timer = nil
        monitoring = false
        lock.unlock()

        monitor.stop()
        if let previous {
            previous.setEventHandler {}
            previous.cancel()
        }
    }

    deinit {
        stopAll()
    }
}

/// Coordinates idle-timeout (default 15 min) and macOS memory-pressure tab hibernation as well as
/// `< 300ms` fast wake restoration using CefBridge Hook 4 and `0600` non-sensitive persistence.
@MainActor
public final class TabHibernationCoordinator {
    nonisolated public static let configurationDidChangeNotification = Notification.Name(
        "com.projectprism.browser.hibernationConfigurationDidChange"
    )
    nonisolated public static let enabledUserInfoKey = "isEnabled"
    nonisolated public static let idleTimeoutSecondsUserInfoKey = "idleTimeoutSeconds"

    public private(set) var configuration: HibernationConfiguration
    public let store: TabHibernationStore
    public let memoryPressureMonitor: any MemoryPressureObserving
    public weak var tabSource: (any HibernationTabSource)?

    public private(set) var lastWakeDurationMs: Double = 0
    public private(set) var totalHibernations: Int = 0
    public private(set) var totalWakes: Int = 0
    public private(set) var lastMemoryPressureLevel: MemoryPressureLevel?

    private let nowProvider: @Sendable () -> Date
    private let lifecycleBox: MonitoringLifecycleBox

    public var isMonitoring: Bool {
        lifecycleBox.isMonitoring
    }

    public var hibernatedCount: Int {
        store.count
    }

    public init(
        store: TabHibernationStore = TabHibernationStore(),
        memoryPressureMonitor: any MemoryPressureObserving = SystemMemoryPressureMonitor(),
        configuration: HibernationConfiguration = HibernationConfiguration(),
        nowProvider: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.store = store
        self.memoryPressureMonitor = memoryPressureMonitor
        self.configuration = configuration
        self.nowProvider = nowProvider
        self.lifecycleBox = MonitoringLifecycleBox(monitor: memoryPressureMonitor)
    }

    public func attach(source: (any HibernationTabSource)?) {
        tabSource = source
    }

    public func updateConfiguration(_ newConfiguration: HibernationConfiguration) {
        let intervalChanged = configuration.checkIntervalSeconds != newConfiguration.checkIntervalSeconds
        configuration = newConfiguration
        if isMonitoring && intervalChanged {
            startMonitoring()
        }
    }

    /// Starts both the macOS memory-pressure monitor and periodic idle evaluation timer.
    public func startMonitoring() {
        memoryPressureMonitor.start { [weak self] level in
            guard let self else { return }
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    _ = self.handleMemoryPressure(level)
                }
            } else {
                DispatchQueue.main.async { [weak self] in
                    MainActor.assumeIsolated {
                        _ = self?.handleMemoryPressure(level)
                    }
                }
            }
        }

        let interval = configuration.checkIntervalSeconds
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(
            deadline: .now() + interval,
            repeating: interval,
            leeway: .seconds(1)
        )
        timer.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                _ = self?.evaluateIdleTabs()
            }
        }
        timer.resume()
        lifecycleBox.setActive(timer: timer)
    }

    /// Stops periodic idle checks and cancels the `DispatchSourceMemoryPressure` monitor cleanly.
    public func stopMonitoring() {
        lifecycleBox.stopAll()
    }

    /// Scans all attached tabs and hibernates every non-active tab idle for at least `idleTimeoutSeconds`.
    /// Never hibernates the currently active tab.
    @discardableResult
    public func evaluateIdleTabs() -> [HibernatedTabRecord] {
        guard configuration.isEnabled, let source = tabSource else {
            return []
        }

        let now = nowProvider()
        let activeID = source.activeHibernatableTabID
        let candidates = source.hibernatableTabs.filter { tab in
            guard tab.id != activeID, !tab.isHibernated, !tab.isProtectedFromHibernation else { return false }
            return now.timeIntervalSince(tab.lastActiveAt) >= configuration.idleTimeoutSeconds
        }

        return hibernateBatch(candidates)
    }

    /// Responds immediately to macOS `.warning` and `.critical` memory pressure signals:
    /// - `.warning`: hibernates the least-recently-used non-active tab(s) (`warningEvictionCount`, default 1).
    /// - `.critical`: hibernates ALL non-active live tabs immediately.
    /// - Never hibernates the currently active tab.
    @discardableResult
    public func handleMemoryPressure(_ level: MemoryPressureLevel) -> [HibernatedTabRecord] {
        lastMemoryPressureLevel = level
        guard configuration.isEnabled, let source = tabSource else {
            return []
        }

        let activeID = source.activeHibernatableTabID
        let nonActiveLiveTabs = source.hibernatableTabs
            .filter { $0.id != activeID && !$0.isHibernated && !$0.isProtectedFromHibernation }
            .sorted { $0.lastActiveAt < $1.lastActiveAt }

        guard !nonActiveLiveTabs.isEmpty else {
            return []
        }

        let targets: [any HibernatableTab]
        switch level {
        case .warning:
            targets = Array(nonActiveLiveTabs.prefix(configuration.warningEvictionCount))
        case .critical:
            targets = nonActiveLiveTabs
        }

        return hibernateBatch(targets)
    }

    /// Captures a sanitized snapshot via CefBridge Hook 4, physically destroys `CefHost` to release RAM,
    /// and persists the non-sensitive snapshot to the `0600` store.
    ///
    /// - Parameter force: When `false`, refuses to hibernate the currently active tab.
    @discardableResult
    public func hibernate(tab: any HibernatableTab, force: Bool = false) -> HibernatedTabRecord? {
        guard !tab.isHibernated else {
            return store.record(for: tab.id)
        }
        if !force, (tabSource?.activeHibernatableTabID == tab.id || tab.isProtectedFromHibernation) {
            return nil
        }

        guard let record = captureAndTeardownSingleTab(tab) else {
            return nil
        }

        try? store.save(record)
        totalHibernations += 1
        tabSource?.hibernationCoordinator(self, didHibernateTabWithID: tab.id, record: record)
        return record
    }

    /// Wakes a hibernated tab by recreating its `PrismCefHostHandle`, navigating to its saved URL,
    /// restoring `(scrollX, scrollY)` and `nonSensitiveFormJson`, and measuring elapsed wake latency.
    @discardableResult
    public func wakeIfNeeded(tab: any HibernatableTab) -> HibernationWakeResult? {
        guard tab.isHibernated else {
            return nil
        }

        let startNanos = DispatchTime.now().uptimeNanoseconds
        let storedRecord = store.record(for: tab.id)
        let recordToRestore = storedRecord ?? HibernatedTabRecord(
            tabId: tab.id,
            url: tab.url,
            title: tab.title,
            scrollX: 0,
            scrollY: 0,
            nonSensitiveFormJson: "{}",
            thumbnailPngData: nil,
            hibernatedAt: nowProvider()
        )

        tab.restoreCefHostFromHibernation(record: recordToRestore)
        try? store.remove(tabId: tab.id)

        let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds - startNanos) / 1_000_000.0
        lastWakeDurationMs = elapsedMs
        totalWakes += 1

        let result = HibernationWakeResult(
            tabId: tab.id,
            record: storedRecord,
            elapsedMs: elapsedMs
        )
        tabSource?.hibernationCoordinator(self, didWakeTabWithID: tab.id, result: result)
        return result
    }

    /// Removes any persisted hibernation snapshot when a tab is permanently closed.
    public func discardSnapshot(for tabId: UUID) {
        try? store.remove(tabId: tabId)
    }

    // MARK: - Hook 4 Capture, Physical Teardown & Fast Thumbnailing

    private func hibernateBatch(_ tabs: [any HibernatableTab]) -> [HibernatedTabRecord] {
        guard !tabs.isEmpty else { return [] }

        var capturedPairs: [(any HibernatableTab, HibernatedTabRecord)] = []
        capturedPairs.reserveCapacity(tabs.count)

        for tab in tabs {
            if let record = captureAndTeardownSingleTab(tab) {
                capturedPairs.append((tab, record))
            }
        }

        guard !capturedPairs.isEmpty else { return [] }

        let records = capturedPairs.map(\.1)
        try? store.saveBatch(records)
        totalHibernations += records.count

        for (tab, record) in capturedPairs {
            tabSource?.hibernationCoordinator(self, didHibernateTabWithID: tab.id, record: record)
        }
        return records
    }

    private func captureAndTeardownSingleTab(_ tab: any HibernatableTab) -> HibernatedTabRecord? {
        guard let handle = tab.cefHost else {
            return nil
        }

        // Capture lightweight thumbnail before physically detaching and destroying the host view.
        let thumbnailData = configuration.captureThumbnails
            ? Self.captureThumbnailPng(from: tab.hostView)
            : nil

        // Hook 4 Step 1: Capture snapshot via CefBridge before teardown.
        let preTeardownSnapshot = prism_cef_host_capture_snapshot(handle)

        // Hook 4 Step 2: Atomically tear down WebContents via CefBridge Hook 4.
        var teardownSnapshot = PrismCefTabSnapshot()
        let tornDown = prism_cef_host_teardown_webcontents(handle, &teardownSnapshot)
        let authoritativeSnapshot = (tornDown && teardownSnapshot.valid)
            ? teardownSnapshot
            : preTeardownSnapshot

        // Extract fields via zero-copy C accessors and run Swift defense-in-depth form sanitization.
        var snapshotCopy = authoritativeSnapshot
        let capturedUrl = withUnsafePointer(to: &snapshotCopy) { ptr in
            String(cString: prism_cef_snapshot_url(ptr))
        }
        let capturedTitle = withUnsafePointer(to: &snapshotCopy) { ptr in
            String(cString: prism_cef_snapshot_title(ptr))
        }
        let rawFormJson = withUnsafePointer(to: &snapshotCopy) { ptr in
            String(cString: prism_cef_snapshot_form_json(ptr))
        }

        let effectiveUrl = capturedUrl.isEmpty ? tab.url : capturedUrl
        let effectiveTitle = capturedTitle.isEmpty ? tab.title : capturedTitle
        let sanitizedFormJson = HibernationFormSanitizer.sanitize(rawFormJson)

        // Hook 4 Step 3: Destroy `PrismCefHostHandle` and release C callback contexts to zero RAM.
        tab.releaseCefHostForHibernation()

        let record = HibernatedTabRecord(
            tabId: tab.id,
            url: effectiveUrl,
            title: effectiveTitle,
            scrollX: snapshotCopy.valid ? snapshotCopy.scroll_x : 0.0,
            scrollY: snapshotCopy.valid ? snapshotCopy.scroll_y : 0.0,
            nonSensitiveFormJson: sanitizedFormJson,
            thumbnailPngData: thumbnailData,
            hibernatedAt: nowProvider()
        )
        tab.markHibernated(record: record)
        return record
    }

    /// Captures a compact PNG preview (capped at 240px longest edge) directly into a small
    /// offscreen bitmap so `.critical` 29-tab bursts never allocate full-resolution Retina
    /// backing buffers or stall the main thread. Returns `nil` when the view has zero bounds.
    public static func captureThumbnailPng(from view: NSView?, maxDimension: CGFloat = 240) -> Data? {
        guard let view else { return nil }
        let bounds = view.bounds
        guard bounds.width > 0, bounds.height > 0 else { return nil }

        let longestEdge = max(bounds.width, bounds.height)
        let scale = longestEdge > maxDimension ? (maxDimension / longestEdge) : 1.0
        let targetWidth = max(1, Int((bounds.width * scale).rounded()))
        let targetHeight = max(1, Int((bounds.height * scale).rounded()))

        guard let scaledRep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: targetWidth,
            pixelsHigh: targetHeight,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ) else {
            return nil
        }

        NSGraphicsContext.saveGraphicsState()
        if let context = NSGraphicsContext(bitmapImageRep: scaledRep) {
            NSGraphicsContext.current = context
            let cgContext = context.cgContext
            cgContext.interpolationQuality = .low
            cgContext.scaleBy(
                x: CGFloat(targetWidth) / bounds.width,
                y: CGFloat(targetHeight) / bounds.height
            )
            if view.wantsLayer, let rootLayer = view.layer {
                rootLayer.render(in: cgContext)
            } else {
                view.displayIgnoringOpacity(bounds, in: context)
            }
        }
        NSGraphicsContext.restoreGraphicsState()

        return scaledRep.representation(using: .png, properties: [:])
    }
}
