import Foundation
import PrismCoreService

@MainActor
public protocol TabManagerDelegate: AnyObject {
    func tabManager(_ manager: TabManager, didAddTab tab: TabItem, selected: Bool)
    func tabManager(_ manager: TabManager, didSelectTab tab: TabItem?)
    func tabManager(_ manager: TabManager, didUpdateTab tab: TabItem)
    func tabManager(_ manager: TabManager, didCloseTabWithID id: UUID)
    func tabManagerDidCloseLastTab(_ manager: TabManager)
}

/// Per-window `@MainActor` tab state machine engineered for smooth 30+ tab management
/// and complete multi-window isolation.
@MainActor
public final class TabManager {
    public weak var delegate: TabManagerDelegate?

    public let windowID: UUID
    public let coreService: PrismCoreService

    public private(set) var tabs: [TabItem] = []
    public private(set) var selectedTabID: UUID?

    /// Cumulative blocked ad/tracker counts per canonical site origin within this window.
    public private(set) var siteBlockedCounts: [String: Int] = [:]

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

    public init(windowID: UUID = UUID(), coreService: PrismCoreService) {
        self.windowID = windowID
        self.coreService = coreService
    }

    @discardableResult
    public func createTab(
        url: String = AddressBarInputResolver.defaultHomeURL,
        select: Bool = true
    ) -> TabItem {
        let tab = TabItem(initialURL: url, coreService: coreService)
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
        if selectedTabID != id {
            selectedTabID = id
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

    /// Closes a tab, tears down its isolated `PrismCefHostHandle`, and selects an adjacent tab.
    /// When the last tab in the window closes, notifies `tabManagerDidCloseLastTab`.
    @discardableResult
    public func closeTab(id: UUID) -> Bool {
        guard let index = tabs.firstIndex(where: { $0.id == id }) else {
            return false
        }

        let removed = tabs.remove(at: index)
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
        return activeTab.navigate(to: rawInput, coreService: coreService)
    }

    @discardableResult
    public func goBackActiveTab() -> Bool {
        guard let activeTab else { return false }
        return activeTab.goBack(coreService: coreService)
    }

    @discardableResult
    public func goForwardActiveTab() -> Bool {
        guard let activeTab else { return false }
        return activeTab.goForward(coreService: coreService)
    }

    @discardableResult
    public func reloadActiveTab() -> Bool {
        guard let activeTab else { return false }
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

    /// Tears down every tab host cleanly when the owning window closes.
    public func teardownAllTabs() {
        let allTabs = tabs
        tabs.removeAll()
        selectedTabID = nil
        for tab in allTabs {
            tab.teardown()
            delegate?.tabManager(self, didCloseTabWithID: tab.id)
        }
    }
}
