import AppKit
import CefBridge
import Foundation
import PrismCoreService
import PrismSecurity
import Testing
@testable import PrismAppCore

@Suite("Brave Tab Context Menu, Muse Relay Fix & Main-Thread Performance Regressions")
@MainActor
struct TabContextMenuMuseRelayAndPerfTests {
    // MARK: - Helpers

    private func makeIsolatedWindow(
        initialURL: String = "https://example.com/home"
    ) -> (WindowManager, BrowserWindowController, BookmarkHistoryStore, UserDefaults, String) {
        let suiteName = "com.projectprism.tests.tabctx.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        let core = PrismCoreService(dataDir: ":memory:")
        let store = BookmarkHistoryStore(storageURL: nil)
        let notifCenter = NotificationCenter()
        let keychain = PrismKeychainStore(backend: InMemoryTestKeychainBackend())
        let authGate = LocalAuthGate(evaluator: StubHumanAuthEvaluator(outcome: .authenticated))
        let wm = WindowManager(
            coreService: core,
            keychainStore: keychain,
            authGate: authGate,
            preferencesStore: defaults,
            notificationCenter: notifCenter
        )
        let controller = BrowserWindowController(
            coreService: core,
            initialURL: initialURL,
            notificationCenter: notifCenter,
            preferencesStore: defaults,
            bookmarkHistoryStore: store,
            keychainStore: keychain,
            authGate: authGate
        )
        controller.delegate = wm
        return (wm, controller, store, defaults, suiteName)
    }

    private func invokeMenuItem(_ menu: NSMenu, titled title: String) -> Bool {
        guard let item = menu.items.first(where: { $0.title == title }),
              item.isEnabled,
              let action = item.action,
              let target = item.target
        else {
            return false
        }
        _ = target.perform(action, with: item)
        return true
    }

    // MARK: - 1. Brave Tab Context Menu Structure & Actions

    @Test("Tab context menu exposes Brave-grade sections and dynamic enabled states")
    func tabContextMenuStructureAndDynamicStates() {
        let (_, controller, _, defaults, suiteName) = makeIsolatedWindow(initialURL: "https://alpha.example.com/")
        defer {
            controller.performCleanupOnClose()
            defaults.removePersistentDomain(forName: suiteName)
        }

        let tabA = controller.tabManager.tabs[0]
        let menuSingle = controller.buildTabContextMenu(forTabID: tabA.id)

        let titles = menuSingle.items.filter { !$0.isSeparatorItem }.map(\.title)
        #expect(titles.contains("在右側新增分頁"))
        #expect(titles.contains("將分頁加入新群組"))
        #expect(titles.contains("將分頁移到新視窗"))
        #expect(titles.contains("在容器中開啟"))
        #expect(titles.contains("將分頁加入新的分割畫面"))
        #expect(titles.contains("重新載入"))
        #expect(titles.contains("複製"))
        #expect(titles.contains("固定"))
        #expect(titles.contains("關閉分頁音訊"))
        #expect(titles.contains("關閉網站音訊"))
        #expect(titles.contains("將分頁新增至閱讀清單"))
        #expect(titles.contains("分享分頁…"))
        #expect(titles.contains("關閉"))
        #expect(titles.contains("關閉重複的分頁"))
        #expect(titles.contains("關閉其他分頁"))
        #expect(titles.contains("關閉右側分頁"))
        #expect(titles.contains("重新開啟已關閉分頁"))
        #expect(titles.contains("將所有分頁加入書籤…"))
        #expect(titles.contains("使用垂直分頁"))

        // With a single open tab and empty closed stack, bulk-close & reopen items must be disabled.
        #expect(menuSingle.items.first(where: { $0.title == "關閉重複的分頁" })?.isEnabled == false)
        #expect(menuSingle.items.first(where: { $0.title == "關閉其他分頁" })?.isEnabled == false)
        #expect(menuSingle.items.first(where: { $0.title == "關閉右側分頁" })?.isEnabled == false)
        #expect(menuSingle.items.first(where: { $0.title == "重新開啟已關閉分頁" })?.isEnabled == false)
    }

    @Test("Tab context actions execute real insert-right, duplicate, pin, groups, audio mute, site mute, and bulk close")
    func tabContextActionsEndToEnd() {
        let (_, controller, _, defaults, suiteName) = makeIsolatedWindow(initialURL: "https://one.example.com/a")
        defer {
            controller.performCleanupOnClose()
            defaults.removePersistentDomain(forName: suiteName)
        }

        let tm = controller.tabManager
        let tab1 = tm.tabs[0]
        let tab2 = tm.createTab(url: "https://two.example.com/b", select: false)
        let tab3 = tm.createTab(url: "https://one.example.com/a", select: false) // duplicate of tab1

        // 1. Insert tab to right of tab1 -> lands at index 1.
        let menu1 = controller.buildTabContextMenu(forTabID: tab1.id)
        #expect(invokeMenuItem(menu1, titled: "在右側新增分頁"))
        #expect(tm.tabs.count == 4)
        #expect(tm.tabs[1].isNewTabPage)

        // 2. Group tab2 into a new color-coded tab group.
        let menu2 = controller.buildTabContextMenu(forTabID: tab2.id)
        #expect(invokeMenuItem(menu2, titled: "將分頁加入新群組"))
        #expect(tab2.groupID != nil)
        #expect(tm.tabGroups.count == 1)

        // 3. Duplicate tab2 -> placed directly right of tab2, inherits URL & group.
        let indexBeforeDup = tm.tabs.firstIndex(where: { $0.id == tab2.id })!
        let menu2b = controller.buildTabContextMenu(forTabID: tab2.id)
        #expect(invokeMenuItem(menu2b, titled: "複製"))
        #expect(tm.tabs[indexBeforeDup + 1].url == tab2.url)
        #expect(tm.tabs[indexBeforeDup + 1].groupID == tab2.groupID)

        // 4. Mute tab audio & verify CefBridge C ABI reflects mute state.
        #expect(!tab1.isAudioMuted)
        if let handle = tab1.cefHost {
            #expect(!prism_cef_host_is_audio_muted(handle))
        }
        let menuMute = controller.buildTabContextMenu(forTabID: tab1.id)
        #expect(invokeMenuItem(menuMute, titled: "關閉分頁音訊"))
        #expect(tab1.isAudioMuted)
        if let handle = tab1.cefHost {
            #expect(prism_cef_host_is_audio_muted(handle))
        }

        // 5. Site-wide audio mute applies to all tabs sharing the origin (tab1 and tab3) and future tabs.
        let menuSiteMute = controller.buildTabContextMenu(forTabID: tab3.id)
        #expect(invokeMenuItem(menuSiteMute, titled: "關閉網站音訊"))
        #expect(tm.isSiteMuted(for: tab1))
        #expect(tm.isSiteMuted(for: tab3))
        #expect(tab3.isAudioMuted)
        let tabSameSiteNew = tm.createTab(url: "https://one.example.com/other", select: false)
        #expect(tabSameSiteNew.isAudioMuted)

        // Unmute site restores all tabs of that origin.
        let menuSiteUnmute = controller.buildTabContextMenu(forTabID: tab3.id)
        #expect(invokeMenuItem(menuSiteUnmute, titled: "開啟網站音訊"))
        #expect(!tm.isSiteMuted(for: tab1))
        #expect(!tab1.isAudioMuted)
        #expect(!tab3.isAudioMuted)

        // 6. Pin tab3 -> moves to index 0, hides close button, protected from closeOtherTabs/closeTabsToRight.
        let menuPin = controller.buildTabContextMenu(forTabID: tab3.id)
        #expect(invokeMenuItem(menuPin, titled: "固定"))
        #expect(tab3.isPinned)
        #expect(tm.tabs.first?.id == tab3.id)
        #expect(controller.tabStripView.isCloseButtonHidden(forTabID: tab3.id) == true)

        // 7. Close duplicate tabs -> closes duplicate of tab2 while keeping pinned tab3 and clicked tab2.
        #expect(tm.hasDuplicateTabs)
        let menuDup = controller.buildTabContextMenu(forTabID: tab2.id)
        #expect(menuDup.items.first(where: { $0.title == "關閉重複的分頁" })?.isEnabled == true)
        #expect(invokeMenuItem(menuDup, titled: "關閉重複的分頁"))
        #expect(!tm.hasDuplicateTabs)

        // 8. Close tabs to right of tab2 -> closes trailing unpinned tabs while keeping pinned tab3 & tab2.
        let trailing = tm.createTab(url: "https://trailing.example.com/", select: false)
        #expect(tm.tabs.last?.id == trailing.id)
        let menuRight = controller.buildTabContextMenu(forTabID: tab2.id)
        #expect(invokeMenuItem(menuRight, titled: "關閉右側分頁"))
        #expect(!tm.tabs.contains(where: { $0.id == trailing.id }))
        #expect(tm.tabs.contains(where: { $0.id == tab3.id })) // pinned protected

        // 9. Reopen closed tab restores `trailing`.
        let menuReopen = controller.buildTabContextMenu(forTabID: tab2.id)
        #expect(invokeMenuItem(menuReopen, titled: "重新開啟已關閉分頁"))
        #expect(tm.tabs.contains(where: { $0.url == "https://trailing.example.com/" }))

        // 10. Close other tabs keeping tab2 -> keeps pinned tab3 + tab2 only.
        let menuOthers = controller.buildTabContextMenu(forTabID: tab2.id)
        #expect(invokeMenuItem(menuOthers, titled: "關閉其他分頁"))
        #expect(tm.tabs.count == 2)
        #expect(tm.tabs.map(\.id) == [tab3.id, tab2.id])
    }

    @Test("Split view, Reading List, Bookmark All Tabs, Move to New Window, Container Open & Vertical Tabs")
    func splitViewReadingListMoveWindowAndVerticalTabs() {
        let (wm, controller, store, defaults, suiteName) = makeIsolatedWindow(initialURL: "https://docs.example.com/guide")
        defer {
            wm.closeAllWindows()
            controller.performCleanupOnClose()
            defaults.removePersistentDomain(forName: suiteName)
        }

        let tm = controller.tabManager
        let tab1 = tm.tabs[0]
        let tab2 = tm.createTab(url: "https://blog.example.com/post", select: true)

        // 1. Split View opens tab2 inside real SidePanelController.
        let menuSplit = controller.buildTabContextMenu(forTabID: tab2.id)
        #expect(invokeMenuItem(menuSplit, titled: "將分頁加入新的分割畫面"))
        #expect(controller.sidePanelController.isVisible)
        #expect(controller.sidePanelController.currentUrl == "https://blog.example.com/post")

        let menuCloseSplit = controller.buildTabContextMenu(forTabID: tab2.id)
        #expect(invokeMenuItem(menuCloseSplit, titled: "關閉分割畫面"))
        #expect(!controller.sidePanelController.isVisible)

        // 2. Reading List add & remove.
        #expect(!controller.isTabInReadingList(url: tab1.url))
        let menuRLAdd = controller.buildTabContextMenu(forTabID: tab1.id)
        #expect(invokeMenuItem(menuRLAdd, titled: "將分頁新增至閱讀清單"))
        #expect(controller.isTabInReadingList(url: tab1.url))
        let menuRLRemove = controller.buildTabContextMenu(forTabID: tab1.id)
        #expect(invokeMenuItem(menuRLRemove, titled: "從閱讀清單移除"))
        #expect(!controller.isTabInReadingList(url: tab1.url))

        // 3. Bookmark All Tabs saves both http(s) tabs into a new folder.
        let saved = controller.bookmarkAllOpenTabs(folderName: "測試分頁組", promptForFolderName: false)
        #expect(saved == 2)
        #expect(store.containsBookmark(url: tab1.url))
        #expect(store.containsBookmark(url: tab2.url))

        // 4. Vertical Tabs toggle hides horizontal strip, shifts toolbar traffic-light inset, shows sidebar, persists.
        #expect(!controller.useVerticalTabs)
        #expect(!controller.toolbarView.isTrafficLightInsetEnabled)
        let menuVert = controller.buildTabContextMenu(forTabID: tab1.id)
        #expect(invokeMenuItem(menuVert, titled: "使用垂直分頁"))
        #expect(controller.useVerticalTabs)
        #expect(controller.tabStripView.isHidden)
        #expect(controller.verticalTabSidebarView.isSidebarVisible)
        #expect(controller.verticalTabSidebarView.renderedTabCount == 2)
        #expect(controller.toolbarView.isTrafficLightInsetEnabled)
        #expect(BrowserPreferencesStore(userDefaults: defaults).loadUseVerticalTabs() == true)

        // Toggle back to horizontal restores everything cleanly.
        controller.setUseVerticalTabs(false, persistAndBroadcast: true)
        #expect(!controller.useVerticalTabs)
        #expect(!controller.tabStripView.isHidden)
        #expect(!controller.verticalTabSidebarView.isSidebarVisible)
        #expect(!controller.toolbarView.isTrafficLightInsetEnabled)

        // 5. Open in Incognito Container spawns an isolated incognito window.
        let incognitoWin = controller.openTabInIncognitoContainer(tabID: tab2.id)
        #expect(incognitoWin != nil)
        #expect(incognitoWin?.isIncognito == true)
        #expect(incognitoWin?.tabManager.activeTab?.url == tab2.url)

        // 6. Move tab to new window transfers URL & mute state and closes tab in source window.
        tab2.setAudioMuted(true)
        let movedWin = controller.moveTabToNewWindow(tabID: tab2.id)
        #expect(movedWin != nil)
        #expect(movedWin?.tabManager.activeTab?.url == tab2.url)
        #expect(movedWin?.tabManager.activeTab?.isAudioMuted == true)
        #expect(!tm.tabs.contains(where: { $0.id == tab2.id }))
    }

    // MARK: - 2. Muse Relay Response Detection & Stale-Streaming Safeguard

    @Test("Muse adapter drops global aria-busy noise and includes markdown/prose selectors + fallback script")
    func museAdapterAndObserveScriptHardening() {
        let muse = WebAiAdapterRegistry.shared.adapter(forURL: "https://muse.ai/")
        #expect(muse != nil)
        #expect(muse?.provider == .museWeb)
        #expect(muse?.streamingIndicatorSelectors.contains("[aria-busy='true']") == false)
        #expect(muse?.responseContainerSelectors.contains(".prose") == true)
        #expect(muse?.responseContainerSelectors.contains("[class*='markdown']") == true)

        let script = LiveBrowserRelayTransport.buildObserveResponseScript(
            adapter: muse!,
            excludedPromptText: "請評估區塊鏈未來價值"
        )
        #expect(script.contains("usedFallback"))
        #expect(script.contains("isInsideChromeOrComposer"))
        #expect(script.contains("isSameAsExcludedPrompt"))
    }

    @Test("MultiAiRelayEngine converges when false-positive streaming flag sticks and shows friendly tab name on timeout")
    func relayStaleStreamingConvergenceAndFriendlyTimeoutName() async throws {
        @MainActor
        final class StaleStreamingTransport: MultiAiRelayTabTransport {
            var sentCount: [String: Int] = [:]
            var keepStuckStreaming: Bool = true
            var neverProduceOutputFor: String?

            func inspectTab(targetID: String) async throws -> RelayTabInspectionSnapshot? {
                switch targetID {
                case "tab-muse-1":
                    return RelayTabInspectionSnapshot(targetID: targetID, url: "https://muse.ai/", title: "聊天室 — 倒霉狗")
                case "tab-gemini-1":
                    return RelayTabInspectionSnapshot(targetID: targetID, url: "https://gemini.google.com/app", title: "Google Gemini")
                default:
                    return nil
                }
            }

            func listAvailableTabs() async throws -> [RelayTabInspectionSnapshot] { [] }

            func sendPrompt(to targetID: String, text: String, adapter: WebAiDomAdapter) async throws {
                sentCount[targetID, default: 0] += 1
            }

            func observeLatestResponse(on targetID: String, adapter: WebAiDomAdapter) async throws -> RelayResponseObservation {
                let count = sentCount[targetID, default: 0]
                guard count > 0, neverProduceOutputFor != targetID else {
                    return RelayResponseObservation(latestMessageText: "", messageCount: 0, isStreaming: false)
                }
                // Simulate Muse generating a complete answer while an unrelated page badge keeps `isStreaming = true`.
                let stuck = (targetID == "tab-muse-1" && keepStuckStreaming)
                return RelayResponseObservation(
                    latestMessageText: "[\(targetID)] 完整回覆內容：區塊鏈應定位為金融結算與合規基礎設施。",
                    messageCount: count,
                    isStreaming: stuck
                )
            }
        }

        // Case A: Friendly display name on true timeout (not raw UUID).
        let timeoutTransport = StaleStreamingTransport()
        timeoutTransport.neverProduceOutputFor = "tab-muse-1"
        let engineA = MultiAiRelayEngine()
        engineA.pollIntervalMs = 20

        let museParticipant = MultiAiRelayParticipant(
            targetID: "tab-muse-1",
            displayName: "聊天室 — 倒霉狗",
            provider: .museWeb,
            allowedOrigin: "https://muse.ai"
        )
        let geminiParticipant = MultiAiRelayParticipant(
            targetID: "tab-gemini-1",
            displayName: "Google Gemini",
            provider: .geminiWeb,
            allowedOrigin: "https://gemini.google.com"
        )

        // Note: MultiAiRelayGuardrails clamps timeout minimum to 5s; use 5s only for timeout verification?
        // Instead, test Moderator turn order + stale streaming convergence within fast stability window first.
        let fastTransport = StaleStreamingTransport()
        fastTransport.keepStuckStreaming = false
        let engineMod = MultiAiRelayEngine()
        engineMod.pollIntervalMs = 15
        let chatgptParticipant = MultiAiRelayParticipant(
            targetID: "tab-gpt-1",
            displayName: "ChatGPT",
            provider: .chatgptWeb,
            allowedOrigin: "https://chatgpt.com"
        )

        @MainActor
        final class ModeratorOrderTransport: MultiAiRelayTabTransport {
            var order: [String] = []
            var sentCount: [String: Int] = [:]
            func inspectTab(targetID: String) async throws -> RelayTabInspectionSnapshot? {
                let map: [String: (String, String)] = [
                    "tab-gpt-1": ("https://chatgpt.com/", "ChatGPT"),
                    "tab-muse-1": ("https://muse.ai/", "聊天室 — 倒霉狗"),
                    "tab-gemini-1": ("https://gemini.google.com/app", "Google Gemini"),
                ]
                guard let info = map[targetID] else { return nil }
                return RelayTabInspectionSnapshot(targetID: targetID, url: info.0, title: info.1)
            }
            func listAvailableTabs() async throws -> [RelayTabInspectionSnapshot] { [] }
            func sendPrompt(to targetID: String, text: String, adapter: WebAiDomAdapter) async throws {
                order.append(targetID)
                sentCount[targetID, default: 0] += 1
            }
            func observeLatestResponse(on targetID: String, adapter: WebAiDomAdapter) async throws -> RelayResponseObservation {
                let c = sentCount[targetID, default: 0]
                return RelayResponseObservation(
                    latestMessageText: c == 0 ? "" : "回覆 \(targetID) #\(c)",
                    messageCount: c,
                    isStreaming: false
                )
            }
        }

        let modTransport = ModeratorOrderTransport()
        try await engineMod.start(
            participants: [chatgptParticipant, museParticipant, geminiParticipant],
            initialPrompt: "評估未來三年價值",
            mode: .moderatorPanel,
            guardrails: MultiAiRelayGuardrails(maxRounds: 1, perTurnTimeoutSeconds: 10, domStabilityWindowMs: 200),
            transport: modTransport
        )
        // Moderator mode: panelists speak first (Muse -> Gemini), then Moderator (ChatGPT) synthesizes last.
        #expect(modTransport.order == ["tab-muse-1", "tab-gemini-1", "tab-gpt-1"])
        #expect(engineMod.state == .completed(totalRounds: 1))

        // Case B: Stale false-positive streaming on Muse converges instead of timing out at 90s.
        let staleTransport = StaleStreamingTransport()
        staleTransport.keepStuckStreaming = true
        let engineStale = MultiAiRelayEngine()
        engineStale.pollIntervalMs = 50
        try await engineStale.start(
            participants: [museParticipant, geminiParticipant],
            initialPrompt: "評估未來三年價值",
            mode: .pingPong,
            guardrails: MultiAiRelayGuardrails(maxRounds: 1, perTurnTimeoutSeconds: 15, domStabilityWindowMs: 200),
            transport: staleTransport
        )
        #expect(engineStale.state == .completed(totalRounds: 1))
        #expect(engineStale.transcript.count == 2)
        #expect(engineStale.transcript[0].senderDisplayName == "聊天室 — 倒霉狗")

        // Case C: Real timeout reports friendly displayName rather than UUID.
        try await engineA.start(
            participants: [museParticipant, geminiParticipant],
            initialPrompt: "測試逾時友善名稱",
            mode: .pingPong,
            guardrails: MultiAiRelayGuardrails(maxRounds: 1, perTurnTimeoutSeconds: 5, domStabilityWindowMs: 200),
            transport: timeoutTransport
        )
        if case .failed(let msg) = engineA.state {
            #expect(msg.contains("聊天室 — 倒霉狗"))
            #expect(!msg.contains("tab-muse-1"))
        } else {
            Issue.record("Expected timeout failure state, got \(engineA.state)")
        }
    }

    // MARK: - 3. Main-Thread Performance & Anti-Churn Regressions

    @Test("BookmarkHistoryStore O(1) lookup, bookmarksVersion isolation, async coalesced persist & BookmarksBarView skip-rebuild")
    func bookmarkHistoryStorePerfAndBarSkipRebuild() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("prism-perf-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = BookmarkHistoryStore(dataDirectory: tempDir)
        let v0 = store.bookmarksVersion
        _ = try store.addBookmark(url: "https://swift.org/", title: "Swift", folderPath: ["書籤列"])
        let v1 = store.bookmarksVersion
        #expect(v1 > v0)
        #expect(store.containsBookmark(url: "https://swift.org/"))
        #expect(!store.containsBookmark(url: "https://not-saved.example.com/"))

        // Recording visits asynchronously MUST NOT bump `bookmarksVersion` (keeps BookmarksBarView rebuild count at 0).
        store.recordVisitAsync(url: "https://visited-1.example.com/", title: "Visited 1")
        store.recordVisitAsync(url: "https://visited-2.example.com/", title: "Visited 2")
        #expect(store.bookmarksVersion == v1)

        // BookmarksBarView.refreshIfNeeded skips rebuilding buttons when bookmarksVersion is unchanged.
        let bar = BookmarksBarView()
        bar.refreshIfNeeded(from: store)
        let btnBefore = bar.renderedBookmarkButton(forBookmarkURL: "https://swift.org/")
        #expect(btnBefore != nil)

        bar.refreshIfNeeded(from: store)
        let btnAfterNoChange = bar.renderedBookmarkButton(forBookmarkURL: "https://swift.org/")
        #expect(btnBefore === btnAfterNoChange)

        // Mutating a bookmark bumps version and triggers refresh.
        _ = try store.addBookmark(url: "https://rust-lang.org/", title: "Rust", folderPath: ["書籤列"])
        bar.refreshIfNeeded(from: store)
        #expect(bar.renderedBookmarkButton(forBookmarkURL: "https://rust-lang.org/") != nil)

        // Flushing pending persistence writes coalesced visits atomically to disk with 0600 permissions.
        store.flushPendingPersistence()
        let reloaded = BookmarkHistoryStore(dataDirectory: tempDir)
        let recent = reloaded.recentHistory(limit: 5)
        #expect(recent.contains(where: { $0.url == "https://visited-1.example.com/" }))
        #expect(recent.contains(where: { $0.url == "https://visited-2.example.com/" }))
    }
}
