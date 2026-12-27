import AppKit
import CefBridge
import Foundation
import PrismAppCore
import PrismCoreService
import Testing

@Suite("Prism Shields Popover & SQLite Persistence Integration Tests")
@MainActor
struct ShieldsPopoverIntegrationTests {
    @Test("ShieldsPopoverViewModel toggles Standard -> Paused -> Aggressive, persists in SQLite, and updates live filtering")
    func shieldsPopoverPerSiteToggleAndPersistence() throws {
        _ = NSApplication.shared
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("prism-shields-popover-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let siteURL = "https://news.example.com/frontpage"
        let siteOrigin = "https://news.example.com"
        let adSubresource = "https://googleads.g.doubleclick.net/pagead/ads?client=ca-pub-777"

        // Session 1: Standard (default) -> Paused -> Aggressive
        do {
            let service = PrismCoreService(dataDir: tempDir.path)
            let controller = BrowserWindowController(coreService: service, initialURL: siteURL)
            defer { controller.performCleanupOnClose() }

            let activeTab = try #require(controller.tabManager.activeTab)
            let popoverVM = controller.makeActiveShieldsPopoverViewModel()

            #expect(popoverVM.origin == siteOrigin)
            #expect(popoverVM.mode == .standard)
            #expect(controller.toolbarView.displayedShieldMode == .standard)

            // Standard mode blocks DoubleClick ad via real CefBridge -> Rust adblock-rust.
            let stdDecision = activeTab.evaluateSubresourceRequest(
                requestURL: adSubresource,
                resourceType: "script"
            )
            #expect(stdDecision.block == true)
            #expect(activeTab.blockedCount == 1)

            // Switch to Paused via Shields Popover ViewModel.
            popoverVM.selectMode(.paused)
            #expect(popoverVM.mode == .paused)
            #expect(activeTab.shieldMode == .paused)
            #expect(controller.toolbarView.displayedShieldMode == .paused)
            #expect(service.getShieldMode(origin: siteOrigin) == .paused)

            // Same ad subresource must immediately be allowed when Paused.
            let pausedDecision = activeTab.evaluateSubresourceRequest(
                requestURL: adSubresource,
                resourceType: "script"
            )
            #expect(pausedDecision.block == false)
            #expect(activeTab.blockedCount == 1)

            // Switch to Aggressive via Shields Popover ViewModel.
            popoverVM.selectMode(.aggressive)
            #expect(popoverVM.mode == .aggressive)
            #expect(activeTab.shieldMode == .aggressive)
            #expect(controller.toolbarView.displayedShieldMode == .aggressive)
            #expect(service.getShieldMode(origin: siteOrigin) == .aggressive)

            // Same ad subresource must immediately be blocked again under Aggressive.
            let aggressiveDecision = activeTab.evaluateSubresourceRequest(
                requestURL: adSubresource,
                resourceType: "script"
            )
            #expect(aggressiveDecision.block == true)
            #expect(activeTab.blockedCount == 2)
        }

        // Session 2: Fresh PrismCoreService pointing at same SQLite dataDir must restore `.aggressive`.
        let restartedService = PrismCoreService(dataDir: tempDir.path)
        #expect(restartedService.getShieldMode(origin: siteOrigin) == .aggressive)

        let restartedController = BrowserWindowController(coreService: restartedService, initialURL: siteURL)
        defer { restartedController.performCleanupOnClose() }

        let restartedVM = restartedController.makeActiveShieldsPopoverViewModel()
        #expect(restartedVM.mode == .aggressive)
        #expect(restartedController.toolbarView.displayedShieldMode == .aggressive)

        // Persist `.paused` and verify a third cold reopen preserves `.paused`.
        restartedVM.selectMode(.paused)
        let thirdService = PrismCoreService(dataDir: tempDir.path)
        #expect(thirdService.getShieldMode(origin: siteOrigin) == .paused)
    }
}
