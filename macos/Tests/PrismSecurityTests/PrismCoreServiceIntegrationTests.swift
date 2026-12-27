import Foundation
import PrismCoreBindings
import PrismCoreService
import PrismSecurity
import Testing

@Suite("PrismCoreService Real UniFFI & Rust Integration Tests")
struct PrismCoreServiceIntegrationTests {
    private func makeTempDir(_ prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test("Prism Shields blocks DoubleClick and YouTube ads, strips tracking params, and persists per-origin modes in SQLite")
    func shieldsBlockingStrippingAndPersistence() throws {
        let tempDir = try makeTempDir("prism-shields-sqlite")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let origin = "https://news.example.com"
        do {
            let service = PrismCoreService(dataDir: tempDir.path)
            #expect(!service.zeroAiConfigPath.isEmpty)
            #expect(service.getShieldMode(origin: origin) == .standard)

            // 1. Block DoubleClick ad request in Standard mode.
            let doubleClick = service.evaluateNetworkRequest(
                requestUrl: "https://googleads.g.doubleclick.net/pagead/ads?client=ca-pub-123",
                sourceUrl: "\(origin)/article",
                resourceType: "script"
            )
            #expect(doubleClick.block == true)
            #expect(doubleClick.matchedRule != nil)
            #expect(doubleClick.redirectUrl == nil)

            // 2. Block YouTube VOD ad_break endpoint in Standard mode.
            let youtubeAd = service.evaluateNetworkRequest(
                requestUrl: "https://www.youtube.com/youtubei/v1/player/ad_break?key=abc",
                sourceUrl: "https://www.youtube.com/watch?v=dQw4w9WgXcQ",
                resourceType: "xhr"
            )
            #expect(youtubeAd.block == true)

            // 3. Strip utm_source and fbclid tracking params via redirectUrl while allowing navigation.
            let tracked = service.evaluateNetworkRequest(
                requestUrl: "https://shop.example.com/item?sku=42&utm_source=newsletter&fbclid=fb123&color=blue#specs",
                sourceUrl: "https://shop.example.com/",
                resourceType: "document"
            )
            #expect(tracked.block == false)
            #expect(tracked.redirectUrl == "https://shop.example.com/item?sku=42&color=blue#specs")

            // 4. Aggressive mode blocks stricter third-party fingerprinting scripts.
            let strictUrl = "https://cdn.optimizely.com/js/12345.js"
            #expect(
                service.evaluateNetworkRequest(
                    requestUrl: strictUrl,
                    sourceUrl: "\(origin)/article",
                    resourceType: "script"
                ).block == false
            )
            service.setShieldMode(origin: origin, mode: .aggressive)
            #expect(service.getShieldMode(origin: origin) == .aggressive)
            #expect(
                service.evaluateNetworkRequest(
                    requestUrl: strictUrl,
                    sourceUrl: "\(origin)/article",
                    resourceType: "script"
                ).block == true
            )

            // 5. Paused mode allows ads and skips tracking param stripping for that origin.
            service.setShieldMode(origin: origin, mode: .paused)
            #expect(service.getShieldMode(origin: origin) == .paused)
            #expect(
                service.evaluateNetworkRequest(
                    requestUrl: "https://googleads.g.doubleclick.net/pagead/ads?client=ca-pub-123",
                    sourceUrl: "\(origin)/article",
                    resourceType: "script"
                ).block == false
            )
            let pausedTracking = service.evaluateNetworkRequest(
                requestUrl: "\(origin)/article?utm_source=x&fbclid=y&id=7",
                sourceUrl: "\(origin)/",
                resourceType: "document"
            )
            #expect(pausedTracking.block == false)
            #expect(pausedTracking.redirectUrl == nil)

            // Persist two distinct origins with different modes before restarting engine.
            service.setShieldMode(origin: "https://strict.example.org", mode: .aggressive)
        }

        // 6. Restart PrismCoreService against the same SQLite dataDir and verify persisted modes.
        let restarted = PrismCoreService(dataDir: tempDir.path)
        #expect(restarted.getShieldMode(origin: origin) == .paused)
        #expect(restarted.getShieldMode(origin: "https://strict.example.org") == .aggressive)
        #expect(
            restarted.evaluateNetworkRequest(
                requestUrl: "https://googleads.g.doubleclick.net/pagead/ads",
                sourceUrl: "\(origin)/reloaded",
                resourceType: "script"
            ).block == false
        )
        #expect(
            restarted.evaluateNetworkRequest(
                requestUrl: "https://cdn.optimizely.com/js/12345.js",
                sourceUrl: "https://strict.example.org/page",
                resourceType: "script"
            ).block == true
        )
    }

    @Test("1,000 Swift -> UniFFI -> Rust evaluateNetworkRequest calls average strictly under 100us (0.1ms)")
    func evaluateNetworkRequestLatencyBenchmark() throws {
        let tempDir = try makeTempDir("prism-latency-bench")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let service = PrismCoreService(dataDir: tempDir.path)
        let samples: [(url: String, source: String, resourceType: String, expectBlock: Bool)] = [
            (
                "https://googleads.g.doubleclick.net/pagead/ads?client=ca-pub-123",
                "https://news.example.com/story",
                "script",
                true
            ),
            (
                "https://www.youtube.com/youtubei/v1/player/ad_break?key=abc",
                "https://www.youtube.com/watch?v=dQw4w9WgXcQ",
                "xhr",
                true
            ),
            (
                "https://shop.example.com/item?sku=42&utm_source=email&fbclid=fb1",
                "https://shop.example.com/",
                "document",
                false
            ),
            (
                "https://news.example.com/assets/app.js",
                "https://news.example.com/story",
                "script",
                false
            ),
        ]

        // Warm-up passes to stabilize CPU caches and Rust adblock matcher state.
        for sample in samples {
            let decision = service.evaluateNetworkRequest(
                requestUrl: sample.url,
                sourceUrl: sample.source,
                resourceType: sample.resourceType
            )
            #expect(decision.block == sample.expectBlock)
        }

        let iterations = 1_000
        let clock = ContinuousClock()
        var blockedCount = 0

        let elapsed = clock.measure {
            for i in 0..<iterations {
                let sample = samples[i % samples.count]
                let decision = service.evaluateNetworkRequest(
                    requestUrl: sample.url,
                    sourceUrl: sample.source,
                    resourceType: sample.resourceType
                )
                if decision.block {
                    blockedCount += 1
                }
            }
        }

        #expect(blockedCount == iterations / 2)
        let totalNanoseconds =
            Double(elapsed.components.seconds) * 1_000_000_000.0
            + Double(elapsed.components.attoseconds) / 1_000_000_000.0
        let avgMicroseconds = (totalNanoseconds / Double(iterations)) / 1_000.0

        print(
            String(
                format: "[PrismCoreService Bench] %d Swift->UniFFI->Rust evaluateNetworkRequest calls: total=%.3fms avg=%.2fus",
                iterations,
                totalNanoseconds / 1_000_000.0,
                avgMicroseconds
            )
        )
        #expect(
            avgMicroseconds < 100.0,
            "Average evaluateNetworkRequest latency \(avgMicroseconds)us exceeded 100us (0.1ms) PRD budget"
        )
    }

    @Test("Zero-AI enforcement, SidePanel lifecycle, read/act guards, fail-closed UI callback, and Esc cancellation")
    func coreTargetReadingActionAndFailClosedCallback() throws {
        let tempDir = try makeTempDir("prism-core-lifecycle")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // Default redActionPromptHandler is nil -> fail-closed (returns false).
        let service = PrismCoreService(dataDir: tempDir.path)

        // Open sidepanel on a safe site (default sidepanel AI read pref is true).
        let opened = try service.controlSidepanel(
            command: .open,
            url: "https://docs.example.com/guide",
            aiReadEnabled: nil
        )
        #expect(opened.isOpen == true)
        #expect(opened.currentUrl == "https://docs.example.com/guide")
        #expect(opened.aiReadEnabled == true)

        // Explicitly disable AI reading on the sidepanel via ToggleAiRead.
        let disabled = try service.controlSidepanel(
            command: .toggleAiRead,
            url: nil,
            aiReadEnabled: false
        )
        #expect(disabled.aiReadEnabled == false)

        // Reading sidepanel while AI reading is disabled must fail with SidePanelAiDisabled.
        do {
            _ = try service.readPage(
                ReadPageRequest(
                    targetId: "@sidepanel",
                    mode: .reader,
                    deltaSinceRev: nil,
                    maxTokens: 1024
                )
            )
            Issue.record("Expected PrismError.SidePanelAiDisabled when sidepanel AI read is disabled")
        } catch let error as PrismError {
            if case .SidePanelAiDisabled = error {
                // Expected
            } else {
                Issue.record("Expected PrismError.SidePanelAiDisabled, got \(error)")
            }
        }

        // Re-enable sidepanel AI read and verify listTargets + readPage + executeAction.
        let toggled = try service.controlSidepanel(
            command: .toggleAiRead,
            url: nil,
            aiReadEnabled: true
        )
        #expect(toggled.aiReadEnabled == true)

        let targets = try service.listTargets()
        #expect(targets.contains(where: { $0.kind == .sidePanel && $0.aiReadEnabled }))

        let page = try service.readPage(
            ReadPageRequest(
                targetId: "@sidepanel",
                mode: .reader,
                deltaSinceRev: nil,
                maxTokens: 1024
            )
        )
        #expect(page.targetId == "@sidepanel")
        #expect(!page.content.isEmpty)

        // Navigating sidepanel to a Zero-AI banking domain must be blocked with ZeroAiDomain.
        do {
            _ = try service.controlSidepanel(
                command: .navigate,
                url: "https://secure.chase.com/accounts",
                aiReadEnabled: nil
            )
            Issue.record("Expected ZeroAiDomain error when navigating sidepanel to chase.com")
        } catch let error as PrismError {
            if case .ZeroAiDomain = error {
                // Expected
            } else {
                Issue.record("Expected PrismError.ZeroAiDomain, got \(error)")
            }
        }

        // Cross-origin navigation after reading docs.example.com triggers cross-origin taint Red prompt.
        // With default nil handler (fail-closed), Rust must reject with TaintCrossOrigin!
        do {
            _ = try service.executeAction(
                ActionRequest(
                    targetId: "@sidepanel",
                    axtreeRev: page.axtreeRev,
                    action: .navigate,
                    nodeId: nil,
                    value: "https://other-origin.example.org/transfer",
                    sourceOrigin: "https://docs.example.com"
                )
            )
            Issue.record("Expected fail-closed rejection on cross-origin tainted navigation")
        } catch let error as PrismError {
            if case .TaintCrossOrigin = error {
                // Expected fail-closed behavior
            } else {
                Issue.record("Expected PrismError.TaintCrossOrigin, got \(error)")
            }
        }

        // Installing an approving handler allows the exact same prompt to receive the RedActionPrompt and succeed.
        final class PromptRecorder: @unchecked Sendable {
            private let lock = NSLock()
            private var captured: [RedActionPrompt] = []
            func record(_ prompt: RedActionPrompt) {
                lock.lock()
                captured.append(prompt)
                lock.unlock()
            }
            var prompts: [RedActionPrompt] {
                lock.lock()
                defer { lock.unlock() }
                return captured
            }
        }
        let recorder = PromptRecorder()
        service.setRedActionPromptHandler { prompt in
            recorder.record(prompt)
            return true
        }

        let actionResult = try service.executeAction(
            ActionRequest(
                targetId: "@sidepanel",
                axtreeRev: page.axtreeRev,
                action: .navigate,
                nodeId: nil,
                value: "https://other-origin.example.org/transfer",
                sourceOrigin: "https://docs.example.com"
            )
        )
        #expect(actionResult.executed == true)
        #expect(actionResult.evaluatedTier == .red)
        #expect(actionResult.newAxtreeRev > page.axtreeRev)
        #expect(recorder.prompts.count == 1)
        #expect(recorder.prompts.first?.isCrossOriginTaint == true)
        #expect(recorder.prompts.first?.targetDomain == "other-origin.example.org")

        // Stale axtreeRev must be rejected.
        do {
            _ = try service.executeAction(
                ActionRequest(
                    targetId: "@sidepanel",
                    axtreeRev: page.axtreeRev,
                    action: .scroll,
                    nodeId: nil,
                    value: "down",
                    sourceOrigin: nil
                )
            )
            Issue.record("Expected StaleAxTreeRev on reused revision")
        } catch let error as PrismError {
            if case .StaleAxTreeRev = error {
                // Expected
            } else {
                Issue.record("Expected PrismError.StaleAxTreeRev, got \(error)")
            }
        }

        // Emergency Esc cancellation must return cleanly and swiftly.
        let cancelStart = ContinuousClock().now
        service.cancelActiveAgent()
        let cancelElapsed = cancelStart.duration(to: ContinuousClock().now)
        #expect(cancelElapsed < .milliseconds(100))

        // Close sidepanel cleanly.
        let closed = try service.controlSidepanel(command: .close)
        #expect(closed.isOpen == false)
    }

    @Test("PrismCoreService is safely callable concurrently across Swift 6 Tasks")
    func concurrentAccessSafety() async throws {
        let tempDir = try makeTempDir("prism-concurrency")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let service = PrismCoreService(dataDir: tempDir.path)

        let totalBlocked = await withTaskGroup(of: Int.self) { group in
            for worker in 0..<8 {
                group.addTask {
                    var blocked = 0
                    for step in 0..<25 {
                        let decision = service.evaluateNetworkRequest(
                            requestUrl: "https://googleads.g.doubleclick.net/pagead/ads?w=\(worker)&s=\(step)",
                            sourceUrl: "https://news.example.com/",
                            resourceType: "script"
                        )
                        if decision.block {
                            blocked += 1
                        }
                        _ = service.isGuardRelaxed()
                    }
                    return blocked
                }
            }
            var sum = 0
            for await count in group {
                sum += count
            }
            return sum
        }

        #expect(totalBlocked == 200)
    }
}
