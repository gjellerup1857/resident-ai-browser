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

    public static let aiControlGroupDefaultName = "AI 操控中"
    public static let aiControlIdleCooldownSeconds: UInt64 = 18

    public private(set) var tabs: [TabItem] = []
    public private(set) var selectedTabID: UUID?
    public private(set) var closedTabsStack: [ClosedTabRecord] = []
    public private(set) var tabGroups: [TabGroup] = []
    /// Identifier of the window's auto-managed AI Control `TabGroup` (if active).
    public private(set) var aiControlGroupID: UUID?
    /// Canonical origins (`scheme://host[:port]`) muted at the site level across all matching tabs.
    public private(set) var mutedOrigins: Set<String> = []
    private var nextTabGroupColorIndex: Int = 0
    private var aiIdleCooldownTask: Task<Void, Never>?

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

    /// Number of currently pinned tabs kept contiguously at the leading edge of `tabs`.
    public var pinnedTabCount: Int {
        tabs.prefix(while: \.isPinned).count
    }

    /// Returns `true` when at least two open tabs resolve to the same normalized URL.
    public var hasDuplicateTabs: Bool {
        var seen: Set<String> = []
        for tab in tabs {
            let key = Self.deduplicationKey(for: tab.url)
            if !seen.insert(key).inserted {
                return true
            }
        }
        return false
    }

    /// Looks up the owning `TabGroup` for `tab`, if any.
    public func group(for tab: TabItem) -> TabGroup? {
        guard let gid = tab.groupID else { return nil }
        return tabGroups.first { $0.id == gid }
    }

    /// Returns `true` if `tab`'s current site origin is muted at the site level.
    public func isSiteMuted(for tab: TabItem) -> Bool {
        let origin = tab.currentOrigin
        guard !origin.isEmpty, origin != AddressBarInputResolver.blankURL else { return false }
        return mutedOrigins.contains(origin)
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
            let origin = updated.currentOrigin
            if self.mutedOrigins.contains(origin), !updated.isAudioMuted {
                updated.setAudioMuted(true)
            }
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

        if mutedOrigins.contains(tab.currentOrigin) {
            tab.setAudioMuted(true)
        }

        if let insertionIndex {
            let minUnpinned = pinnedTabCount
            let clampedIndex = min(max(insertionIndex, minUnpinned), tabs.count)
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
    public func openOrFocusSettingsTab(
        section: SettingsTab = .appearance,
        autofillSubpage: AutofillSubpage? = nil
    ) -> TabItem {
        let targetURL = (section == .autofill ? autofillSubpage?.settingsURL : nil) ?? section.settingsURL
        if let existing = tabs.first(where: \.isSettingsPage) {
            _ = selectTab(id: existing.id)
            existing.updateInternalSettingsRoute(to: section, autofillSubpage: autofillSubpage)
            return existing
        }
        return createTab(url: targetURL, select: true)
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

    /// Reorders tabs in place (e.g., from `TabStripView` drag-to-reorder), preserving the pinned cluster boundary.
    @discardableResult
    public func moveTab(from sourceIndex: Int, to destinationIndex: Int) -> Bool {
        guard tabs.indices.contains(sourceIndex),
              tabs.indices.contains(destinationIndex),
              sourceIndex != destinationIndex
        else {
            return false
        }
        let sourceTab = tabs[sourceIndex]
        let pinnedCount = pinnedTabCount
        let clampedDestination: Int
        if sourceTab.isPinned {
            clampedDestination = min(max(destinationIndex, 0), max(0, pinnedCount - 1))
        } else {
            clampedDestination = min(max(destinationIndex, pinnedCount), tabs.count - 1)
        }
        guard clampedDestination != sourceIndex else { return false }
        let moved = tabs.remove(at: sourceIndex)
        tabs.insert(moved, at: clampedDestination)
        delegate?.tabManager(self, didReorderTabs: tabs)
        return true
    }

    // MARK: - Brave-Grade Tab Context Actions (Pin, Mute, Groups, Duplicate, Bulk Close)

    /// Opens a new tab directly to the right of `tabID` (or right after the pinned cluster if `tabID` is pinned).
    @discardableResult
    public func insertTabToRight(
        of tabID: UUID,
        url: String = AddressBarInputResolver.defaultHomeURL,
        select: Bool = true
    ) -> TabItem {
        let insertionIndex: Int?
        if let idx = tabs.firstIndex(where: { $0.id == tabID }) {
            insertionIndex = tabs[idx].isPinned ? pinnedTabCount : (idx + 1)
        } else {
            insertionIndex = nil
        }
        return createTab(url: url, select: select, atIndex: insertionIndex)
    }

    /// Reloads any specific tab by ID (waking it first if hibernated), without requiring it to be active.
    @discardableResult
    public func reloadTab(id: UUID) -> Bool {
        guard let tab = tabs.first(where: { $0.id == id }) else { return false }
        if tab.isHibernated {
            _ = tab.wakeIfNeeded(using: hibernationCoordinator)
        }
        return tab.reload(coreService: coreService)
    }

    /// Duplicates `id` immediately to its right, preserving its URL, group assignment, and mute state.
    @discardableResult
    public func duplicateTab(id: UUID) -> TabItem? {
        guard let sourceIdx = tabs.firstIndex(where: { $0.id == id }) else { return nil }
        let source = tabs[sourceIdx]
        let targetIndex = source.isPinned ? pinnedTabCount : (sourceIdx + 1)
        let copy = createTab(url: source.url, select: true, atIndex: targetIndex)
        if let groupID = source.groupID {
            copy.setGroupID(groupID)
        }
        if source.isAudioMuted {
            copy.setAudioMuted(true)
        }
        if !source.title.isEmpty && source.title != copy.title {
            copy.updateTitle(source.title)
        }
        return copy
    }

    /// Pins or unpins a tab, automatically keeping all pinned tabs contiguously at the leading edge.
    @discardableResult
    public func setTabPinned(_ pinned: Bool, id: UUID) -> Bool {
        guard let currentIndex = tabs.firstIndex(where: { $0.id == id }) else { return false }
        let tab = tabs[currentIndex]
        guard tab.isPinned != pinned else { return true }

        let targetIndex: Int
        if pinned {
            // Place at the end of the leading pinned cluster.
            let existingPinned = tabs.prefix(while: \.isPinned).count
            targetIndex = existingPinned
            tab.setPinned(true)
            // Pinned tabs are kept compact outside tab groups (matching Brave/Chrome).
            if tab.groupID != nil {
                tab.setGroupID(nil)
                pruneEmptyTabGroups()
            }
        } else {
            // Unpin: place right after the remaining pinned tabs.
            tab.setPinned(false)
            let remainingPinned = tabs.filter(\.isPinned).count
            targetIndex = remainingPinned
        }

        let removed = tabs.remove(at: currentIndex)
        let boundedTarget = min(max(targetIndex, 0), tabs.count)
        tabs.insert(removed, at: boundedTarget)
        delegate?.tabManager(self, didReorderTabs: tabs)
        delegate?.tabManager(self, didUpdateTab: removed)
        return true
    }

    /// Toggles pinned state for `id` and returns the new `isPinned` value.
    @discardableResult
    public func togglePinTab(id: UUID) -> Bool {
        guard let tab = tabs.first(where: { $0.id == id }) else { return false }
        let next = !tab.isPinned
        _ = setTabPinned(next, id: id)
        return next
    }

    /// Toggles audio mute on a single tab and returns the new `isAudioMuted` value.
    @discardableResult
    public func toggleMuteTab(id: UUID) -> Bool {
        guard let tab = tabs.first(where: { $0.id == id }) else { return false }
        let next = !tab.isAudioMuted
        tab.setAudioMuted(next)
        return next
    }

    /// Toggles site-wide audio muting for `tabID`'s canonical origin across all open and future tabs.
    /// Returns the new site-muted state (`true` = muted, `false` = unmuted).
    @discardableResult
    public func toggleMuteSite(forTabID id: UUID) -> Bool {
        guard let tab = tabs.first(where: { $0.id == id }) else { return false }
        let origin = tab.currentOrigin
        guard !origin.isEmpty, origin != AddressBarInputResolver.blankURL else {
            return toggleMuteTab(id: id)
        }
        let willMute: Bool
        if mutedOrigins.contains(origin) {
            mutedOrigins.remove(origin)
            willMute = false
        } else {
            mutedOrigins.insert(origin)
            willMute = true
        }
        for candidate in tabs where candidate.currentOrigin == origin {
            candidate.setAudioMuted(willMute)
        }
        return willMute
    }

    /// Creates a new named color-coded tab group and assigns `tabID` to it.
    @discardableResult
    public func createTabGroup(
        name: String? = nil,
        color: TabGroupColor? = nil,
        withTabID tabID: UUID
    ) -> TabGroup? {
        guard let tab = tabs.first(where: { $0.id == tabID }) else { return nil }
        if tab.isPinned {
            _ = setTabPinned(false, id: tabID)
        }
        let palette = TabGroupColor.allCases
        let chosenColor = color ?? palette[nextTabGroupColorIndex % palette.count]
        nextTabGroupColorIndex += 1
        let trimmedName = name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let resolvedName = trimmedName.isEmpty ? "群組 \(tabGroups.count + 1)" : trimmedName
        let group = TabGroup(name: resolvedName, color: chosenColor)
        tabGroups.append(group)
        tab.setGroupID(group.id)
        pruneEmptyTabGroups()
        delegate?.tabManager(self, didReorderTabs: tabs)
        return group
    }

    /// Adds `tabID` to an existing `TabGroup`.
    @discardableResult
    public func addTab(_ tabID: UUID, toGroup groupID: UUID) -> Bool {
        guard let tab = tabs.first(where: { $0.id == tabID }),
              tabGroups.contains(where: { $0.id == groupID })
        else {
            return false
        }
        if tab.isPinned {
            _ = setTabPinned(false, id: tabID)
        }
        tab.setGroupID(groupID)
        pruneEmptyTabGroups()
        delegate?.tabManager(self, didReorderTabs: tabs)
        return true
    }

    /// Removes `tabID` from its current `TabGroup`, pruning the group if empty.
    @discardableResult
    public func removeTabFromGroup(_ tabID: UUID) -> Bool {
        guard let tab = tabs.first(where: { $0.id == tabID }), tab.groupID != nil else {
            return false
        }
        tab.setGroupID(nil)
        if tab.isAiControlled {
            tab.setAiControlState(controlled: false)
        }
        pruneEmptyTabGroups()
        delegate?.tabManager(self, didReorderTabs: tabs)
        return true
    }

    /// Renames or recolors an existing `TabGroup` and refreshes member tab cards.
    @discardableResult
    public func renameTabGroup(id groupID: UUID, name: String, color: TabGroupColor? = nil) -> Bool {
        guard let idx = tabGroups.firstIndex(where: { $0.id == groupID }) else { return false }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            tabGroups[idx].name = trimmed
        }
        if let color {
            tabGroups[idx].color = color
        }
        delegate?.tabManager(self, didReorderTabs: tabs)
        return true
    }

    /// Toggles collapsed/expanded state on a Brave/Chrome tab group pill.
    @discardableResult
    public func toggleTabGroupCollapsed(id groupID: UUID) -> Bool {
        guard let idx = tabGroups.firstIndex(where: { $0.id == groupID }) else { return false }
        tabGroups[idx].isCollapsed.toggle()
        delegate?.tabManager(self, didReorderTabs: tabs)
        return true
    }

    /// Marks the tab matching `targetID` as actively operated by an AI channel, grouping it
    /// into this window's highlighted Brave/Chrome AI Control tab group and clustering all
    /// AI-operated tabs contiguously WITHOUT switching `selectedTabID` or stealing user focus.
    @discardableResult
    public func markTabUnderAiControl(
        targetID: String,
        source: String = "AI",
        autoScheduleCooldown: Bool = true
    ) -> TabGroup? {
        let resolvedTab: TabItem?
        if targetID == DualTargetConstants.activeTabTargetID {
            resolvedTab = activeTab
        } else {
            resolvedTab = tab(withTargetID: targetID)
        }
        guard let resolvedTab else { return nil }
        return markTabUnderAiControl(
            tabID: resolvedTab.id,
            source: source,
            autoScheduleCooldown: autoScheduleCooldown
        )
    }

    /// Marks `tabID` as actively operated by an AI channel, ensuring it belongs to the window's
    /// dedicated highlighted AI Control tab group without altering the user's selected tab.
    @discardableResult
    public func markTabUnderAiControl(
        tabID: UUID,
        source: String = "AI",
        autoScheduleCooldown: Bool = true
    ) -> TabGroup? {
        guard let tabIndex = tabs.firstIndex(where: { $0.id == tabID }) else { return nil }
        let tab = tabs[tabIndex]
        let cleanSource = source.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedSource = cleanSource.isEmpty ? "AI" : cleanSource

        // Respect user-pinned tabs: keep them pinned in place while still highlighting them
        // as AI-controlled and protecting them from hibernation.
        if tab.isPinned {
            tab.setAiControlState(controlled: true, source: resolvedSource)
            delegate?.tabManager(self, didUpdateTab: tab)
            return aiControlGroupID.flatMap { id in tabGroups.first(where: { $0.id == id }) }
        }

        let groupIndex: Int
        if let existingID = aiControlGroupID,
           let idx = tabGroups.firstIndex(where: { $0.id == existingID })
        {
            tabGroups[idx].isAiManaged = true
            tabGroups[idx].isAiActivelyOperating = true
            tabGroups[idx].aiAgentLabel = resolvedSource
            groupIndex = idx
        } else {
            let group = TabGroup(
                name: Self.aiControlGroupDefaultName,
                color: .purple,
                isAiManaged: true,
                isAiActivelyOperating: true,
                isCollapsed: false,
                aiAgentLabel: resolvedSource
            )
            tabGroups.append(group)
            aiControlGroupID = group.id
            groupIndex = tabGroups.count - 1
        }

        let targetGroup = tabGroups[groupIndex]
        let previousGroupID = tab.groupID
        tab.setAiControlState(controlled: true, source: resolvedSource)
        if previousGroupID != targetGroup.id {
            tab.setGroupID(targetGroup.id)
            clusterTabContiguouslyWithGroup(tabID: tabID, groupID: targetGroup.id)
        }
        pruneEmptyTabGroups()

        if autoScheduleCooldown {
            scheduleAiIdleCooldown()
        }
        delegate?.tabManager(self, didReorderTabs: tabs)
        return tabGroups.first(where: { $0.id == targetGroup.id })
    }

    /// Releases a single tab from AI control and removes it from the AI Control group without closing it.
    @discardableResult
    public func releaseTabFromAiControl(tabID: UUID) -> Bool {
        guard let tab = tabs.first(where: { $0.id == tabID }) else { return false }
        let wasAi = tab.isAiControlled || (aiControlGroupID != nil && tab.groupID == aiControlGroupID)
        guard wasAi else { return false }
        tab.setAiControlState(controlled: false)
        if let aiID = aiControlGroupID, tab.groupID == aiID {
            tab.setGroupID(nil)
        }
        pruneEmptyTabGroups()
        delegate?.tabManager(self, didReorderTabs: tabs)
        return true
    }

    /// Updates whether the AI Control group is actively executing (pulsing glow vs. calm steady highlight).
    public func setAiGroupActivelyOperating(_ active: Bool) {
        guard let aiID = aiControlGroupID,
              let idx = tabGroups.firstIndex(where: { $0.id == aiID })
        else {
            return
        }
        guard tabGroups[idx].isAiActivelyOperating != active else { return }
        tabGroups[idx].isAiActivelyOperating = active
        if !active {
            aiIdleCooldownTask?.cancel()
            aiIdleCooldownTask = nil
        }
        delegate?.tabManager(self, didReorderTabs: tabs)
    }

    /// Releases all AI-controlled tabs and dissolves the AI Control group without closing tabs or switching focus.
    public func dismissAiControlGroup() {
        aiIdleCooldownTask?.cancel()
        aiIdleCooldownTask = nil
        let targetGroupID = aiControlGroupID
        var changed = false
        for tab in tabs {
            if tab.isAiControlled {
                tab.setAiControlState(controlled: false)
                changed = true
            }
            if let targetGroupID, tab.groupID == targetGroupID {
                tab.setGroupID(nil)
                changed = true
            }
        }
        if let targetGroupID {
            tabGroups.removeAll { $0.id == targetGroupID }
            aiControlGroupID = nil
            changed = true
        }
        pruneEmptyTabGroups()
        if changed {
            delegate?.tabManager(self, didReorderTabs: tabs)
        }
    }

    /// Navigates the tab matching `targetID` strictly in the background WITHOUT changing `selectedTabID`
    /// or stealing user focus.
    @discardableResult
    public func navigateTabInBackground(targetID: String, to rawInput: String) -> Bool {
        let targetTab: TabItem?
        if targetID == DualTargetConstants.activeTabTargetID {
            targetTab = activeTab
        } else {
            targetTab = tab(withTargetID: targetID)
        }
        guard let targetTab else { return false }
        if targetTab.isHibernated {
            _ = targetTab.wakeIfNeeded(using: hibernationCoordinator)
        }
        return targetTab.navigate(
            to: rawInput,
            coreService: coreService,
            searchEngine: defaultSearchEngine,
            extendedSearchEngine: defaultExtendedSearchEngine
        )
    }

    private func clusterTabContiguouslyWithGroup(tabID: UUID, groupID: UUID) {
        guard let currentIndex = tabs.firstIndex(where: { $0.id == tabID }) else { return }
        let otherGroupIndices = tabs.indices.filter { idx in
            tabs[idx].id != tabID && tabs[idx].groupID == groupID
        }
        guard let lastGroupIndex = otherGroupIndices.max() else { return }
        let desiredIndex = (currentIndex < lastGroupIndex) ? lastGroupIndex : (lastGroupIndex + 1)
        let minUnpinned = pinnedTabCount
        let clampedDest = min(max(desiredIndex, minUnpinned), tabs.count - 1)
        guard clampedDest != currentIndex else { return }
        let moved = tabs.remove(at: currentIndex)
        tabs.insert(moved, at: clampedDest)
    }

    private func scheduleAiIdleCooldown() {
        aiIdleCooldownTask?.cancel()
        let cooldownNanos = Self.aiControlIdleCooldownSeconds * 1_000_000_000
        aiIdleCooldownTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: cooldownNanos)
            guard !Task.isCancelled, let self else { return }
            self.setAiGroupActivelyOperating(false)
        }
    }

    /// Closes all duplicate tabs sharing the same normalized URL, keeping `keepingTabID` (if provided)
    /// and pinned tabs in preference to later duplicates. Returns the number of closed tabs.
    @discardableResult
    public func closeDuplicateTabs(keepingTabID: UUID? = nil) -> Int {
        var keptKeyByURL: [String: UUID] = [:]
        // Prioritize the explicitly kept tab and pinned tabs first.
        if let keepingTabID, let kept = tabs.first(where: { $0.id == keepingTabID }) {
            keptKeyByURL[Self.deduplicationKey(for: kept.url)] = kept.id
        }
        for tab in tabs where tab.isPinned {
            let key = Self.deduplicationKey(for: tab.url)
            if keptKeyByURL[key] == nil {
                keptKeyByURL[key] = tab.id
            }
        }
        var toClose: [UUID] = []
        for tab in tabs {
            let key = Self.deduplicationKey(for: tab.url)
            if let keptID = keptKeyByURL[key] {
                if keptID != tab.id && !tab.isPinned {
                    toClose.append(tab.id)
                }
            } else {
                keptKeyByURL[key] = tab.id
            }
        }
        var closedCount = 0
        for id in toClose {
            if closeTab(id: id) {
                closedCount += 1
            }
        }
        return closedCount
    }

    /// Returns whether there is at least one unpinned tab other than `keepingTabID` that can be closed.
    public func hasOtherClosableTabs(keepingTabID: UUID) -> Bool {
        tabs.contains { $0.id != keepingTabID && !$0.isPinned }
    }

    /// Closes all unpinned tabs other than `keepingTabID` (protecting pinned tabs like Brave/Chrome).
    @discardableResult
    public func closeOtherTabs(keepingTabID: UUID) -> Int {
        guard tabs.contains(where: { $0.id == keepingTabID }) else { return 0 }
        let toClose = tabs.filter { $0.id != keepingTabID && !$0.isPinned }.map(\.id)
        var closedCount = 0
        for id in toClose {
            if closeTab(id: id) {
                closedCount += 1
            }
        }
        return closedCount
    }

    /// Returns whether there is at least one unpinned tab positioned to the right of `tabID`.
    public func hasClosableTabsToRight(ofTabID tabID: UUID) -> Bool {
        guard let idx = tabs.firstIndex(where: { $0.id == tabID }), idx + 1 < tabs.count else {
            return false
        }
        return tabs[(idx + 1)...].contains { !$0.isPinned }
    }

    /// Closes all unpinned tabs positioned to the right of `tabID`.
    @discardableResult
    public func closeTabsToRight(ofTabID tabID: UUID) -> Int {
        guard let idx = tabs.firstIndex(where: { $0.id == tabID }), idx + 1 < tabs.count else {
            return 0
        }
        let toClose = tabs[(idx + 1)...].filter { !$0.isPinned }.map(\.id)
        var closedCount = 0
        for id in toClose {
            if closeTab(id: id) {
                closedCount += 1
            }
        }
        return closedCount
    }

    private func pruneEmptyTabGroups() {
        let activeGroupIDs = Set(tabs.compactMap(\.groupID))
        tabGroups.removeAll { !activeGroupIDs.contains($0.id) }
        if let aiID = aiControlGroupID, !activeGroupIDs.contains(aiID) {
            aiControlGroupID = nil
            aiIdleCooldownTask?.cancel()
            aiIdleCooldownTask = nil
        }
    }

    private static func deduplicationKey(for rawURL: String) -> String {
        if let safe = MigrationURLSanitizer.sanitize(rawURL) {
            return MigrationURLSanitizer.normalizedKey(for: safe)
        }
        return rawURL.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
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
        let closedHadGroup = removed.groupID != nil
        removed.teardown()
        pruneEmptyTabGroups()
        delegate?.tabManager(self, didCloseTabWithID: id)
        if closedHadGroup && !tabs.isEmpty {
            delegate?.tabManager(self, didReorderTabs: tabs)
        }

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
        var groupCounts: [UUID: Int] = [:]
        for tab in tabs where !tab.isPinned {
            if let gid = tab.groupID {
                groupCounts[gid, default: 0] += 1
            }
        }
        return tabs.enumerated().map { index, tab in
            snapshot(for: tab, atIndex: index, groupCounts: groupCounts)
        }
    }

    public func snapshot(for tab: TabItem) -> TabStripItemSnapshot {
        let index = tabs.firstIndex(where: { $0.id == tab.id }) ?? 0
        var groupCounts: [UUID: Int] = [:]
        for candidate in tabs where !candidate.isPinned {
            if let gid = candidate.groupID {
                groupCounts[gid, default: 0] += 1
            }
        }
        return snapshot(for: tab, atIndex: index, groupCounts: groupCounts)
    }

    private func snapshot(
        for tab: TabItem,
        atIndex index: Int,
        groupCounts: [UUID: Int]
    ) -> TabStripItemSnapshot {
        let tabGroup = tab.isPinned ? nil : group(for: tab)
        let gid = tabGroup?.id
        let isFirstInGroup: Bool
        let isLastInGroup: Bool
        if let gid {
            let prevMatches = (index > 0) && (!tabs[index - 1].isPinned) && (tabs[index - 1].groupID == gid)
            let nextMatches = (index + 1 < tabs.count) && (!tabs[index + 1].isPinned) && (tabs[index + 1].groupID == gid)
            isFirstInGroup = !prevMatches
            isLastInGroup = !nextMatches
        } else {
            isFirstInGroup = false
            isLastInGroup = false
        }
        return TabStripItemSnapshot(
            id: tab.id,
            title: tab.title,
            isLoading: tab.isLoading,
            blockedCount: tab.blockedCount,
            isSelected: tab.id == selectedTabID,
            faviconURL: tab.faviconURL,
            isHibernated: tab.isHibernated,
            isPinned: tab.isPinned,
            isAudioMuted: tab.isAudioMuted,
            groupID: gid,
            groupName: tabGroup?.name,
            groupColor: tabGroup?.color,
            isAiControlled: tab.isAiControlled,
            aiControlSource: tab.aiControlSource,
            isGroupAiManaged: tabGroup?.isAiManaged ?? false,
            isGroupAiActivelyOperating: tabGroup?.isAiActivelyOperating ?? false,
            isGroupCollapsed: tabGroup?.isCollapsed ?? false,
            isFirstInGroup: isFirstInGroup,
            isLastInGroup: isLastInGroup,
            groupMemberCount: gid.map { groupCounts[$0, default: 1] } ?? 0
        )
    }

    /// Looks up a tab by its `targetID` (`tab-<uuid>`).
    public func tab(withTargetID targetID: String) -> TabItem? {
        tabs.first { $0.targetID == targetID }
    }

    /// Stops hibernation monitoring and tears down every tab host cleanly when the owning window closes.
    public func teardownAllTabs() {
        aiIdleCooldownTask?.cancel()
        aiIdleCooldownTask = nil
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
