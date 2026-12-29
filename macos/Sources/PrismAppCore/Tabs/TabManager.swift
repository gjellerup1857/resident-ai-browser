import Foundation
import PrismCoreService

/// Immutable entry pushed onto `TabManager.closedTabsStack` when a tab closes (`⌘⇧T` restore).
public struct ClosedTabRecord: Equatable, Sendable {
    public let url: String
    public let title: String
    public let originalIndex: Int
    public let closedAt: Date

    public init(url: String, title: String, originalIndex: Int, closedAt: Date = Date()) {
        self.url = url
        self.title = title
        self.originalIndex = originalIndex
        self.closedAt = closedAt
    }
}

@MainActor
public protocol TabManagerDelegate: AnyObject {
    func tabManager(_ manager: TabManager, didAddTab tab: TabItem, selected: Bool)
    func tabManager(_ manager: TabManager, didSelectTab tab: TabItem?)
    func tabManager(_ manager: TabManager, didUpdateTab tab: TabItem)
    func tabManager(_ manager: TabManager, didCloseTabWithID id: UUID)
    func tabManagerDidCloseLastTab(_ manager: TabManager)
    func tabManager(_ manager: TabManager, didReorderTabs tabs: [TabItem])
    func tabManager(_ manager: TabManager, didHibernateTab tab: TabItem, record: HibernatedTabRecord)
    func tabManager(_ manager: TabManager, didWakeTab tab: TabItem, result: HibernationWakeResult)
    func tabManager(_ manager: TabManager, willDestroyCefHost handle: OpaquePointer, for tab: TabItem)
}

public extension TabManagerDelegate {
    func tabManager(_ manager: TabManager, didReorderTabs tabs: [TabItem]) {}
    func tabManager(_ manager: TabManager, didHibernateTab tab: TabItem, record: HibernatedTabRecord) {}
    func tabManager(_ manager: TabManager, didWakeTab tab: TabItem, result: HibernationWakeResult) {}
    func tabManager(_ manager: TabManager, willDestroyCefHost handle: OpaquePointer, for tab: TabItem) {}
}

/// Per-window `@MainActor` tab state machine engineered for smooth 30+ tab management,
/// complete multi-window isolation, drag reordering, `⌘⇧T` closed-tab restoration,
/// `⌃Tab`/`⌃⇧Tab` cycling, popup tab spawning, and stateful tab hibernation.
@MainActor
public final class TabManager: HibernationTabSource {
    public static let maxClosedTabsHistory = 32

    public weak var delegate: TabManagerDelegate?

    public let windowID: UUID
    public let coreService: PrismCoreService
    public let hibernationCoordinator: TabHibernationCoordinator
    public let isIncognito: Bool

    private var _defaultSearchEngine: SearchEnginePreference
    private var _defaultExtendedSearchEngine: ExtendedSearchEngine

    public var defaultSearchEngine: SearchEnginePreference {
        get { _defaultSearchEngine }
        set {
            _defaultSearchEngine = newValue
            _defaultExtendedSearchEngine = ExtendedSearchEngine(legacy: newValue)
        }
    }

    /// Full 8-engine search preference (Google, DuckDuckGo, Brave Search, Bing, Yahoo, Ecosia, Kagi, Startpage)
    /// used for Omnibox queries without silently degrading non-legacy engines back to Google.
    public var defaultExtendedSearchEngine: ExtendedSearchEngine {
        get { _defaultExtendedSearchEngine }
        set {
            _defaultExtendedSearchEngine = newValue
            _defaultSearchEngine = newValue.legacyPreference ?? .google
        }
    }

    public private(set) var tabs: [TabItem] = []
    public private(set) var selectedTabID: UUID?
    public private(set) var closedTabsStack: [ClosedTabRecord] = []

    /// Cumulative blocked ad/tracker counts per canonical site origin within this window.
    public private(set) var siteBlockedCounts: [String: Int] = [:]

    private let ephemeralSnapshotDirectory: URL?

    public var activeTab: TabItem? {
        guard let selectedTabID else { return nil }
        return tabs.first { $0.id == selectedTabID }
    }

    public var selectedIndex: Int? {
        guard let selectedTabID else { return nil }
        return tabs.firstIndex { $0.id == selectedTabID }
    }

    public var tabCount: Int {
        tabs.count
    }

    public var hibernatedTabCount: Int {
        tabs.filter(\.isHibernated).count
    }

    public var canReopenClosedTab: Bool {
        !closedTabsStack.isEmpty
    }

    /// Recently closed tabs ordered newest-first for display in the Brave overflow menu History submenu.
    public var recentlyClosedTabEntries: [ClosedTabMenuEntry] {
        closedTabsStack.reversed().enumerated().map { index, record in
            let displayTitle = record.title.trimmingCharacters(in: .whitespacesAndNewlines)
            return ClosedTabMenuEntry(
                id: "\(index)-\(record.closedAt.timeIntervalSince1970)-\(record.url)",
                title: displayTitle.isEmpty ? AddressBarInputResolver.displayTitle(for: record.url) : displayTitle,
                url: record.url
            )
        }
    }

    /// Current active tab zoom level expressed as an integer percentage (`25...500`, default `100`).
    public var activeTabZoomPercent: Int {
        let zoom = activeTab?.zoomLevel ?? 0.0
        let rawPercent = Int(round(pow(1.2, zoom) * 100.0))
        return min(500, max(25, rawPercent))
    }

    /// Cumulative blocked ad/tracker request count across all active and historical sites in this window.
    public var totalBlockedRequests: Int {
        let siteTotal = siteBlockedCounts.values.reduce(0, +)
        let activeTabsTotal = tabs.reduce(0) { $0 + $1.blockedCount }
        return max(siteTotal, activeTabsTotal)
    }

    /// Resolved per-window hibernation snapshot storage file URL.
    public var hibernationStoreURL: URL {
        hibernationCoordinator.store.storageURL
    }

    /// Canonical per-window hibernation snapshot filename isolating concurrent browser windows
    /// sharing the same persistent `PrismCoreService.dataDirectoryPath`.
    public static func hibernationSnapshotFileName(for windowID: UUID) -> String {
        "hibernation-snapshots-\(windowID.uuidString.lowercased()).json"
    }

    public init(
        windowID: UUID = UUID(),
        coreService: PrismCoreService,
        hibernationCoordinator: TabHibernationCoordinator? = nil,
        startHibernationMonitoring: Bool = true,
        defaultSearchEngine: SearchEnginePreference = .google,
        isIncognito: Bool = false,
        defaultExtendedSearchEngine: ExtendedSearchEngine? = nil
    ) {
        self.windowID = windowID
        self.coreService = coreService
        let resolvedExtended = defaultExtendedSearchEngine ?? ExtendedSearchEngine(legacy: defaultSearchEngine)
        self._defaultExtendedSearchEngine = resolvedExtended
        self._defaultSearchEngine = resolvedExtended.legacyPreference ?? defaultSearchEngine
        self.isIncognito = isIncognito

        if let provided = hibernationCoordinator {
            self.hibernationCoordinator = provided
            self.ephemeralSnapshotDirectory = nil
        } else {
            let (storeURL, ephemeralDir) = Self.resolveHibernationStoreURL(
                coreService: coreService,
                windowID: windowID
            )
            self.ephemeralSnapshotDirectory = ephemeralDir
            let store = TabHibernationStore(storageURL: storeURL)
            self.hibernationCoordinator = TabHibernationCoordinator(
                store: store,
                memoryPressureMonitor: SystemMemoryPressureMonitor(),
                configuration: HibernationConfiguration()
            )
        }

        self.hibernationCoordinator.attach(source: self)
        if startHibernationMonitoring {
            self.hibernationCoordinator.startMonitoring()
        }
    }

    @discardableResult
    public func createTab(
        url: String = AddressBarInputResolver.defaultHomeURL,
        select: Bool = true,
        atIndex insertionIndex: Int? = nil
    ) -> TabItem {
        let now = Date()
        if select, let previous = activeTab {
            previous.markActive(at: now)
        }

        let tab = TabItem(
            initialURL: url,
            coreService: coreService,
            searchEngine: defaultSearchEngine,
            createdAt: now,
            isIncognito: isIncognito,
            extendedSearchEngine: defaultExtendedSearchEngine
        )
        tab.onStateUpdated = { [weak self] updated in
            guard let self else { return }
            self.delegate?.tabManager(self, didUpdateTab: updated)
        }
        tab.onSiteBlockedHit = { [weak self] _, origin, delta in
            guard let self else { return }
            self.siteBlockedCounts[origin, default: 0] += delta
        }
        tab.onWillDestroyCefHost = { [weak self] destroyedTab, handle in
            guard let self else { return }
            self.delegate?.tabManager(self, willDestroyCefHost: handle, for: destroyedTab)
        }
        tab.onPopupRequested = { [weak self] sourceTab, targetURL in
            guard let self else { return }
            self.handlePopupRequest(from: sourceTab, targetURL: targetURL)
        }

        if let insertionIndex {
            let clampedIndex = min(max(insertionIndex, 0), tabs.count)
            tabs.insert(tab, at: clampedIndex)
        } else {
            tabs.append(tab)
        }

        if select || selectedTabID == nil {
            selectedTabID = tab.id
            tab.markActive(at: now)
        }

        delegate?.tabManager(self, didAddTab: tab, selected: selectedTabID == tab.id)
        if selectedTabID == tab.id {
            delegate?.tabManager(self, didSelectTab: tab)
        }
        return tab
    }

    /// Focuses an existing in-tab Settings tab (`prism://settings/*`) and routes it to `section`,
    /// or creates and selects a new Settings tab when none exists yet (Brave desktop behavior).
    @discardableResult
    public func openOrFocusSettingsTab(section: SettingsTab = .appearance) -> TabItem {
        if let existing = tabs.first(where: \.isSettingsPage) {
            _ = selectTab(id: existing.id)
            existing.updateInternalSettingsRoute(to: section)
            return existing
        }
        return createTab(url: section.settingsURL, select: true)
    }

    @discardableResult
    public func selectTab(id: UUID) -> TabItem? {
        guard let tab = tabs.first(where: { $0.id == id }) else {
            return nil
        }

        let now = Date()
        if let previousID = selectedTabID, previousID != id,
           let previousTab = tabs.first(where: { $0.id == previousID })
        {
            previousTab.markActive(at: now)
        }

        let selectionChanged = selectedTabID != id
        selectedTabID = id

        // Automatically wake a hibernated tab (< 300ms) when selected.
        if tab.isHibernated {
            _ = tab.wakeIfNeeded(using: hibernationCoordinator)
        }
        tab.markActive(at: now)

        if selectionChanged {
            delegate?.tabManager(self, didSelectTab: tab)
        }
        return tab
    }

    /// Standard macOS `Cmd+1..9` tab selection:
    /// - `1...8` selects the 1-based tab index if present.
    /// - `9` selects the last tab in the window (matching Brave/Chrome/Safari behavior).
    @discardableResult
    public func selectTab(shortcutNumber: Int) -> TabItem? {
        guard !tabs.isEmpty, (1...9).contains(shortcutNumber) else {
            return nil
        }
        let target: TabItem
        if shortcutNumber == 9 {
            target = tabs[tabs.count - 1]
        } else {
            let index = shortcutNumber - 1
            guard tabs.indices.contains(index) else { return nil }
            target = tabs[index]
        }
        return selectTab(id: target.id)
    }

    /// Cycles forward to the next tab (`⌃Tab`), wrapping around to index 0 after the final tab.
    @discardableResult
    public func selectNextTab() -> TabItem? {
        guard !tabs.isEmpty else { return nil }
        guard let currentIndex = selectedIndex else {
            return selectTab(id: tabs[0].id)
        }
        let nextIndex = (currentIndex + 1) % tabs.count
        return selectTab(id: tabs[nextIndex].id)
    }

    /// Cycles backward to the previous tab (`⌃⇧Tab`), wrapping around to the last tab from index 0.
    @discardableResult
    public func selectPreviousTab() -> TabItem? {
        guard !tabs.isEmpty else { return nil }
        guard let currentIndex = selectedIndex else {
            return selectTab(id: tabs[tabs.count - 1].id)
        }
        let prevIndex = (currentIndex - 1 + tabs.count) % tabs.count
        return selectTab(id: tabs[prevIndex].id)
    }

    /// Reorders tabs in place (e.g., from `TabStripView` drag-to-reorder).
    @discardableResult
    public func moveTab(from sourceIndex: Int, to destinationIndex: Int) -> Bool {
        guard tabs.indices.contains(sourceIndex),
              tabs.indices.contains(destinationIndex),
              sourceIndex != destinationIndex
        else {
            return false
        }
        let moved = tabs.remove(at: sourceIndex)
        tabs.insert(moved, at: destinationIndex)
        delegate?.tabManager(self, didReorderTabs: tabs)
        return true
    }

    /// Closes a tab, records it in `closedTabsStack` for `⌘⇧T` restore, tears down its isolated
    /// `PrismCefHostHandle`, discards any persisted hibernation snapshot, and selects an adjacent tab.
    @discardableResult
    public func closeTab(id: UUID) -> Bool {
        guard let index = tabs.firstIndex(where: { $0.id == id }) else {
            return false
        }

        let removed = tabs.remove(at: index)
        pushClosedTabRecord(ClosedTabRecord(
            url: removed.url,
            title: removed.title,
            originalIndex: index,
            closedAt: Date()
        ))

        hibernationCoordinator.discardSnapshot(for: id)
        removed.teardown()
        delegate?.tabManager(self, didCloseTabWithID: id)

        if tabs.isEmpty {
            selectedTabID = nil
            delegate?.tabManager(self, didSelectTab: nil)
            delegate?.tabManagerDidCloseLastTab(self)
            return true
        }

        if selectedTabID == id {
            let nextIndex = min(index, tabs.count - 1)
            let nextTab = tabs[nextIndex]
            selectedTabID = nextTab.id
            if nextTab.isHibernated {
                _ = nextTab.wakeIfNeeded(using: hibernationCoordinator)
            }
            nextTab.markActive()
            delegate?.tabManager(self, didSelectTab: nextTab)
        }
        return true
    }

    @discardableResult
    public func closeActiveTab() -> Bool {
        guard let selectedTabID else { return false }
        return closeTab(id: selectedTabID)
    }

    /// Restores the most recently closed tab at its original position (`⌘⇧T`).
    @discardableResult
    public func reopenLastClosedTab() -> TabItem? {
        guard let record = closedTabsStack.popLast() else {
            return nil
        }
        let restored = createTab(
            url: record.url,
            select: true,
            atIndex: min(record.originalIndex, tabs.count)
        )
        if !record.title.isEmpty && record.title != restored.title {
            restored.updateTitle(record.title)
        }
        return restored
    }

    @discardableResult
    public func navigateActiveTab(to rawInput: String) -> Bool {
        guard let activeTab else { return false }
        if activeTab.isHibernated {
            _ = activeTab.wakeIfNeeded(using: hibernationCoordinator)
        }
        return activeTab.navigate(
            to: rawInput,
            coreService: coreService,
            searchEngine: defaultSearchEngine,
            extendedSearchEngine: defaultExtendedSearchEngine
        )
    }

    @discardableResult
    public func goBackActiveTab() -> Bool {
        guard let activeTab else { return false }
        if activeTab.isHibernated {
            _ = activeTab.wakeIfNeeded(using: hibernationCoordinator)
        }
        return activeTab.goBack(coreService: coreService)
    }

    @discardableResult
    public func goForwardActiveTab() -> Bool {
        guard let activeTab else { return false }
        if activeTab.isHibernated {
            _ = activeTab.wakeIfNeeded(using: hibernationCoordinator)
        }
        return activeTab.goForward(coreService: coreService)
    }

    @discardableResult
    public func reloadActiveTab() -> Bool {
        guard let activeTab else { return false }
        if activeTab.isHibernated {
            _ = activeTab.wakeIfNeeded(using: hibernationCoordinator)
        }
        return activeTab.reload(coreService: coreService)
    }

    @discardableResult
    public func stopLoadingActiveTab() -> Bool {
        guard let activeTab else { return false }
        return activeTab.stopLoading()
    }

    @discardableResult
    public func zoomInActiveTab() -> Double {
        guard let activeTab else { return 0.0 }
        if activeTab.isHibernated {
            _ = activeTab.wakeIfNeeded(using: hibernationCoordinator)
        }
        return activeTab.zoomIn()
    }

    @discardableResult
    public func zoomOutActiveTab() -> Double {
        guard let activeTab else { return 0.0 }
        if activeTab.isHibernated {
            _ = activeTab.wakeIfNeeded(using: hibernationCoordinator)
        }
        return activeTab.zoomOut()
    }

    @discardableResult
    public func resetZoomActiveTab() -> Double {
        guard let activeTab else { return 0.0 }
        if activeTab.isHibernated {
            _ = activeTab.wakeIfNeeded(using: hibernationCoordinator)
        }
        return activeTab.resetZoom()
    }

    public func findInActiveTab(query: String, forward: Bool = true, matchCase: Bool = false, findNext: Bool = false) {
        guard let activeTab else { return }
        if activeTab.isHibernated {
            _ = activeTab.wakeIfNeeded(using: hibernationCoordinator)
        }
        activeTab.find(query: query, forward: forward, matchCase: matchCase, findNext: findNext)
    }

    public func stopFindingInActiveTab(clearSelection: Bool = true) {
        activeTab?.stopFinding(clearSelection: clearSelection)
    }

    /// Synchronizes all tabs matching `origin` after a per-site ShieldMode change.
    public func applyShieldModeUpdate(origin: String, mode: ShieldMode) {
        for tab in tabs where tab.currentOrigin == origin {
            tab.shieldMode = mode
            delegate?.tabManager(self, didUpdateTab: tab)
        }
    }

    public func blockedCountForSite(origin: String) -> Int {
        siteBlockedCounts[origin, default: 0]
    }

    public func stripSnapshots() -> [TabStripItemSnapshot] {
        tabs.map { snapshot(for: $0) }
    }

    public func snapshot(for tab: TabItem) -> TabStripItemSnapshot {
        TabStripItemSnapshot(
            id: tab.id,
            title: tab.title,
            isLoading: tab.isLoading,
            blockedCount: tab.blockedCount,
            isSelected: tab.id == selectedTabID,
            faviconURL: tab.faviconURL,
            isHibernated: tab.isHibernated
        )
    }

    /// Looks up a tab by its `targetID` (`tab-<uuid>`).
    public func tab(withTargetID targetID: String) -> TabItem? {
        tabs.first { $0.targetID == targetID }
    }

    /// Stops hibernation monitoring and tears down every tab host cleanly when the owning window closes.
    public func teardownAllTabs() {
        hibernationCoordinator.stopMonitoring()
        hibernationCoordinator.attach(source: nil)

        let allTabs = tabs
        tabs.removeAll()
        selectedTabID = nil
        for tab in allTabs {
            hibernationCoordinator.discardSnapshot(for: tab.id)
            tab.teardown()
            delegate?.tabManager(self, didCloseTabWithID: tab.id)
        }

        if let ephemeralSnapshotDirectory {
            try? FileManager.default.removeItem(at: ephemeralSnapshotDirectory)
        }
    }

    // MARK: - Private Helpers

    private func pushClosedTabRecord(_ record: ClosedTabRecord) {
        closedTabsStack.append(record)
        if closedTabsStack.count > Self.maxClosedTabsHistory {
            closedTabsStack.removeFirst(closedTabsStack.count - Self.maxClosedTabsHistory)
        }
    }

    /// Handles CEF `OnBeforePopup` (`target="_blank"`): spawns a safe new tab directly to the right
    /// of `sourceTab`, rejecting non-http(s) executable schemes (`javascript:`, `data:`, `file:`).
    private func handlePopupRequest(from sourceTab: TabItem, targetURL: String) {
        let trimmed = targetURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let parsed = URL(string: trimmed),
              let scheme = parsed.scheme?.lowercased(),
              (scheme == "http" || scheme == "https"),
              parsed.host != nil
        else {
            return
        }
        let insertionIndex = tabs.firstIndex(where: { $0.id == sourceTab.id }).map { $0 + 1 }
        _ = createTab(url: parsed.absoluteString, select: true, atIndex: insertionIndex)
    }

    // MARK: - `HibernationTabSource`

    public var hibernatableTabs: [any HibernatableTab] {
        tabs
    }

    public var activeHibernatableTabID: UUID? {
        selectedTabID
    }

    public func hibernationCoordinator(
        _ coordinator: TabHibernationCoordinator,
        didHibernateTabWithID tabId: UUID,
        record: HibernatedTabRecord
    ) {
        guard let tab = tabs.first(where: { $0.id == tabId }) else { return }
        delegate?.tabManager(self, didHibernateTab: tab, record: record)
        delegate?.tabManager(self, didUpdateTab: tab)
    }

    public func hibernationCoordinator(
        _ coordinator: TabHibernationCoordinator,
        didWakeTabWithID tabId: UUID,
        result: HibernationWakeResult
    ) {
        guard let tab = tabs.first(where: { $0.id == tabId }) else { return }
        delegate?.tabManager(self, didWakeTab: tab, result: result)
        delegate?.tabManager(self, didUpdateTab: tab)
    }

    // MARK: - Isolated Storage Path Resolution

    private static func resolveHibernationStoreURL(
        coreService: PrismCoreService,
        windowID: UUID
    ) -> (storeURL: URL, ephemeralDir: URL?) {
        let isolatedFileName = hibernationSnapshotFileName(for: windowID)
        let dataDir = coreService.dataDirectoryPath
        if dataDir == ":memory:" || dataDir.isEmpty {
            let tempDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("prism-hibernation-\(windowID.uuidString)", isDirectory: true)
            return (tempDir.appendingPathComponent(isolatedFileName), tempDir)
        }
        let dirURL = URL(fileURLWithPath: dataDir, isDirectory: true)
        return (dirURL.appendingPathComponent(isolatedFileName), nil)
    }
}
