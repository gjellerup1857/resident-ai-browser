import Foundation
import PrismCoreService

@MainActor
public protocol TabManagerDelegate: AnyObject {
    func tabManager(_ manager: TabManager, didAddTab tab: TabItem, selected: Bool)
    func tabManager(_ manager: TabManager, didSelectTab tab: TabItem?)
    func tabManager(_ manager: TabManager, didUpdateTab tab: TabItem)
    func tabManager(_ manager: TabManager, didCloseTabWithID id: UUID)
    func tabManagerDidCloseLastTab(_ manager: TabManager)
    func tabManager(_ manager: TabManager, didHibernateTab tab: TabItem, record: HibernatedTabRecord)
    func tabManager(_ manager: TabManager, didWakeTab tab: TabItem, result: HibernationWakeResult)
}

public extension TabManagerDelegate {
    func tabManager(_ manager: TabManager, didHibernateTab tab: TabItem, record: HibernatedTabRecord) {}
    func tabManager(_ manager: TabManager, didWakeTab tab: TabItem, result: HibernationWakeResult) {}
}

/// Per-window `@MainActor` tab state machine engineered for smooth 30+ tab management,
/// complete multi-window isolation, and stateful tab hibernation (memory pressure + 15-min idle).
@MainActor
public final class TabManager: HibernationTabSource {
    public weak var delegate: TabManagerDelegate?

    public let windowID: UUID
    public let coreService: PrismCoreService
    public let hibernationCoordinator: TabHibernationCoordinator

    public private(set) var tabs: [TabItem] = []
    public private(set) var selectedTabID: UUID?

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

    public init(
        windowID: UUID = UUID(),
        coreService: PrismCoreService,
        hibernationCoordinator: TabHibernationCoordinator? = nil,
        startHibernationMonitoring: Bool = true
    ) {
        self.windowID = windowID
        self.coreService = coreService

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
        select: Bool = true
    ) -> TabItem {
        let now = Date()
        if select, let previous = activeTab {
            previous.markActive(at: now)
        }

        let tab = TabItem(initialURL: url, coreService: coreService, createdAt: now)
        tab.onStateUpdated = { [weak self] updated in
            guard let self else { return }
            self.delegate?.tabManager(self, didUpdateTab: updated)
        }
        tab.onSiteBlockedHit = { [weak self] _, origin, delta in
            guard let self else { return }
            self.siteBlockedCounts[origin, default: 0] += delta
        }

        tabs.append(tab)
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
    /// - `9` selects the last tab in the window (matching Safari/Chrome/Arc behavior).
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

    /// Closes a tab, tears down its isolated `PrismCefHostHandle`, discards any persisted
    /// hibernation snapshot, and selects an adjacent tab (waking it if hibernated).
    @discardableResult
    public func closeTab(id: UUID) -> Bool {
        guard let index = tabs.firstIndex(where: { $0.id == id }) else {
            return false
        }

        let removed = tabs.remove(at: index)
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

    @discardableResult
    public func navigateActiveTab(to rawInput: String) -> Bool {
        guard let activeTab else { return false }
        if activeTab.isHibernated {
            _ = activeTab.wakeIfNeeded(using: hibernationCoordinator)
        }
        return activeTab.navigate(to: rawInput, coreService: coreService)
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
            isSelected: tab.id == selectedTabID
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
        let dataDir = coreService.dataDirectoryPath
        if dataDir == ":memory:" || dataDir.isEmpty {
            let tempDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("prism-hibernation-\(windowID.uuidString)", isDirectory: true)
            return (tempDir.appendingPathComponent(TabHibernationStore.defaultFileName), tempDir)
        }
        let dirURL = URL(fileURLWithPath: dataDir, isDirectory: true)
        return (dirURL.appendingPathComponent(TabHibernationStore.defaultFileName), nil)
    }
}
