import AppKit
import CefBridge
import Darwin
import Foundation
import PrismAppCore
import PrismCoreService
import PrismSecurity
import Testing

@Suite("Sprint 4 Local MCP Client Config, Sparkle 2 Updates & Sprint 3 Hardening Regression Tests", .serialized)
@MainActor
struct McpClientIntegrationAndHardeningTests {
    // MARK: - 1. MCP Client Config Generator (Cursor / Claude Desktop / Gemini CLI)

    @Test("McpClientConfigGenerator produces valid stdio & loopback HTTP JSON for Cursor, Claude Desktop, and Gemini CLI with zero plaintext tokens")
    func clientConfigGeneratorProducesValidSafeJson() throws {
        let options = McpClientConfigOptions(
            serverName: "project-prism",
            executablePath: "/Applications/Prism.app/Contents/MacOS/prism-mcp-server",
            dataDir: "/Users/test/Library/Application Support/com.projectprism.browser.macos/core",
            zeroAiConfigPath: "/Applications/Prism.app/Contents/Resources/zero_ai_domains.toml",
            httpEndpointURL: "http://127.0.0.1:49200/mcp",
            tokenFilePath: "/Users/test/Library/Application Support/com.projectprism.browser.macos/core/mcp-bearer.token"
        )

        // Verify canonical config file paths for all 3 supported local clients.
        #expect(McpClientKind.cursor.defaultConfigFilePath == "~/.cursor/mcp.json")
        #expect(McpClientKind.claudeDesktop.defaultConfigFilePath == "~/Library/Application Support/Claude/claude_desktop_config.json")
        #expect(McpClientKind.geminiCli.defaultConfigFilePath == "~/.gemini/settings.json")

        for client in McpClientKind.allCases {
            // 1. stdio mode: valid JSON, exact command + args, zero token placeholders.
            let stdioConfig = try McpClientConfigGenerator.generate(
                for: client,
                transport: .stdio,
                options: options
            )
            #expect(stdioConfig.targetConfigPath == client.defaultConfigFilePath)
            #expect(stdioConfig.tokenSetupInstruction == nil)
            #expect(stdioConfig.securityNotice.contains("Zero-AI"))

            let stdioData = try #require(stdioConfig.jsonSnippet.data(using: .utf8))
            let stdioRoot = try #require(try JSONSerialization.jsonObject(with: stdioData) as? [String: Any])
            let stdioServers = try #require(stdioRoot[client.rootServersKey] as? [String: Any])
            let stdioEntry = try #require(stdioServers["project-prism"] as? [String: Any])
            #expect(stdioEntry["command"] as? String == options.executablePath)
            let args = try #require(stdioEntry["args"] as? [String])
            #expect(args.contains("--transport"))
            #expect(args.contains("stdio"))
            #expect(args.contains("--data-dir"))
            #expect(args.contains(options.dataDir!))
            #expect(args.contains("--zero-ai-config"))
            #expect(args.contains(options.zeroAiConfigPath!))

            // 2. Streamable HTTP mode: valid JSON, strict loopback endpoint, ${PRISM_MCP_TOKEN} placeholder only.
            let httpConfig = try McpClientConfigGenerator.generate(
                for: client,
                transport: .streamableHttp,
                options: options
            )
            #expect(httpConfig.tokenSetupInstruction?.contains("PRISM_MCP_TOKEN") == true)
            #expect(httpConfig.tokenSetupInstruction?.contains("0600") == true)

            let httpData = try #require(httpConfig.jsonSnippet.data(using: .utf8))
            let httpRoot = try #require(try JSONSerialization.jsonObject(with: httpData) as? [String: Any])
            let httpServers = try #require(httpRoot[client.rootServersKey] as? [String: Any])
            let httpEntry = try #require(httpServers["project-prism"] as? [String: Any])
            let headers = try #require(httpEntry["headers"] as? [String: String])
            #expect(headers["Authorization"] == "Bearer ${PRISM_MCP_TOKEN}")

            switch client {
            case .antigravity:
                #expect(httpEntry["serverUrl"] as? String == "http://127.0.0.1:49200/mcp")
            case .cursor, .claudeDesktop, .chatGPT, .geminiApp, .museCode:
                #expect(httpEntry["url"] as? String == "http://127.0.0.1:49200/mcp")
            case .geminiCli:
                #expect(httpEntry["httpUrl"] as? String == "http://127.0.0.1:49200/mcp")
            }
        }

        // Security gate: generator must reject non-loopback HTTP endpoints and embedded credentials.
        let insecureEndpoints = [
            "http://0.0.0.0:49200/mcp",
            "http://192.168.1.50:49200/mcp",
            "https://evil.example.com/mcp",
            "http://user:pass@127.0.0.1:49200/mcp",
        ]
        for badEndpoint in insecureEndpoints {
            let badOptions = McpClientConfigOptions(httpEndpointURL: badEndpoint)
            #expect(throws: McpClientConfigGeneratorError.self) {
                _ = try McpClientConfigGenerator.generate(
                    for: .cursor,
                    transport: .streamableHttp,
                    options: badOptions
                )
            }
        }
    }

    @Test("LocalMcpServerController binary resolution priority and strict 0600 / loopback validation")
    func localMcpControllerResolutionAndSecurityChecks() throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("prism-mcp-resolve-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let fm = FileManager.default
        let explicitBin = tempRoot.appendingPathComponent("custom/prism-mcp-server")
        let bundleDir = tempRoot.appendingPathComponent("Prism.app/Contents/MacOS", isDirectory: true)
        let bundleMainExec = bundleDir.appendingPathComponent("PrismApp")
        let bundleSiblingBin = bundleDir.appendingPathComponent("prism-mcp-server")
        let releaseBin = tempRoot.appendingPathComponent("repo/target/release/prism-mcp-server")
        let debugBin = tempRoot.appendingPathComponent("repo/target/debug/prism-mcp-server")

        func createExecutable(at url: URL) throws {
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try "#!/bin/sh\nexit 0\n".write(to: url, atomically: true, encoding: .utf8)
            try fm.setAttributes([.posixPermissions: NSNumber(value: Int16(0o755))], ofItemAtPath: url.path)
        }

        try createExecutable(at: debugBin)
        try createExecutable(at: releaseBin)
        try createExecutable(at: bundleMainExec)
        try createExecutable(at: bundleSiblingBin)
        try createExecutable(at: explicitBin)

        let repoRoot = tempRoot.appendingPathComponent("repo", isDirectory: true)

        // Priority 1: Explicit path beats bundle sibling & dev targets.
        let p1 = LocalMcpServerController.resolveExecutableURL(
            explicitPath: explicitBin.path,
            bundleExecutableURL: bundleMainExec,
            searchRoots: [repoRoot]
        )
        #expect(p1.url?.path == explicitBin.standardizedFileURL.path)

        // Priority 2: Bundle sibling beats target/release & target/debug.
        let p2 = LocalMcpServerController.resolveExecutableURL(
            explicitPath: nil,
            bundleExecutableURL: bundleMainExec,
            searchRoots: [repoRoot]
        )
        #expect(p2.url?.path == bundleSiblingBin.standardizedFileURL.path)

        // Priority 3a: target/release beats target/debug when bundle sibling absent.
        try fm.removeItem(at: bundleSiblingBin)
        let p3Release = LocalMcpServerController.resolveExecutableURL(
            explicitPath: nil,
            bundleExecutableURL: bundleMainExec,
            searchRoots: [repoRoot]
        )
        #expect(p3Release.url?.path == releaseBin.standardizedFileURL.path)

        // Priority 3b: target/debug used when target/release absent.
        try fm.removeItem(at: releaseBin)
        let p3Debug = LocalMcpServerController.resolveExecutableURL(
            explicitPath: nil,
            bundleExecutableURL: bundleMainExec,
            searchRoots: [repoRoot]
        )
        #expect(p3Debug.url?.path == debugBin.standardizedFileURL.path)

        // Loopback bind validation.
        #expect(LocalMcpServerController.isStrictLoopbackBindAddress("127.0.0.1:49200") == true)
        #expect(LocalMcpServerController.isStrictLoopbackBindAddress("127.0.0.1:0") == false)
        #expect(LocalMcpServerController.isStrictLoopbackBindAddress("0.0.0.0:49200") == false)
        #expect(LocalMcpServerController.isStrictLoopbackBindAddress("192.168.0.10:49200") == false)

        // 0600 token file security validation (rejects 0644 & symlinks; wraps valid 0600 in RedactedSecretValue).
        let looseTokenURL = tempRoot.appendingPathComponent("loose.token")
        try "secret-token-loose-12345\n".write(to: looseTokenURL, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: NSNumber(value: Int16(0o644))], ofItemAtPath: looseTokenURL.path)
        #expect(throws: LocalMcpServerError.self) {
            _ = try LocalMcpServerController.loadVerifiedToken(fromPath: looseTokenURL.path)
        }

        let strictTokenURL = tempRoot.appendingPathComponent("strict.token")
        try "secret-token-strict-987654321\n".write(to: strictTokenURL, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: NSNumber(value: Int16(0o600))], ofItemAtPath: strictTokenURL.path)

        let symlinkURL = tempRoot.appendingPathComponent("symlink.token")
        try fm.createSymbolicLink(at: symlinkURL, withDestinationURL: strictTokenURL)
        #expect(throws: LocalMcpServerError.self) {
            _ = try LocalMcpServerController.loadVerifiedToken(fromPath: symlinkURL.path)
        }

        let redacted = try LocalMcpServerController.loadVerifiedToken(fromPath: strictTokenURL.path)
        #expect(redacted.exposeUTF8String() == "secret-token-strict-987654321")
        #expect(String(describing: redacted) == RedactedSecretValue.redactedPlaceholder)
        #expect(!String(reflecting: redacted).contains("secret-token-strict-987654321"))
    }

    // MARK: - 2. Sparkle 2 Appcast XML Parsing, SemVer Comparison & Security Gates

    @Test("SparkleUpdateController parses Appcast XML, compares semantic versions, rejects insecure/unsigned entries, and exposes menu item")
    func sparkleAppcastParsingAndSecurityValidation() async throws {
        _ = NSApplication.shared

        // 1. Verify BrowserMenuBuilder adds "檢查更新…" (`checkForUpdates:`) to the Application menu.
        let mainMenu = BrowserMenuBuilder.makeMainMenu()
        let appSubmenu = try #require(mainMenu.items.first?.submenu)
        let updateMenuItem = appSubmenu.items.first {
            $0.title == "檢查更新…" && $0.action == #selector(BrowserMenuActions.checkForUpdates(_:))
        }
        #expect(updateMenuItem != nil)

        // 2. Appcast mixing valid signed HTTPS releases with insecure HTTP and unsigned entries.
        let mixedAppcastXML = """
        <?xml version="1.0" encoding="utf-8"?>
        <rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
          <channel>
            <title>Project Prism macOS Releases</title>
            <item>
              <title>Insecure HTTP Tampered Release</title>
              <sparkle:version>999</sparkle:version>
              <sparkle:shortVersionString>9.9.9</sparkle:shortVersionString>
              <enclosure url="http://evil.example.com/Prism-9.9.9.dmg" length="51200000" type="application/octet-stream" sparkle:edSignature="ZmFrZVNpZ25hdHVyZQ==" />
            </item>
            <item>
              <title>Unsigned HTTPS Release</title>
              <sparkle:version>500</sparkle:version>
              <sparkle:shortVersionString>5.0.0</sparkle:shortVersionString>
              <enclosure url="https://releases.projectprism.app/macos/Prism-5.0.0.dmg" length="51200000" type="application/octet-stream" />
            </item>
            <item>
              <title>Version 1.0.0-alpha.1</title>
              <sparkle:version>100</sparkle:version>
              <sparkle:shortVersionString>1.0.0-alpha.1</sparkle:shortVersionString>
              <sparkle:minimumSystemVersion>14.0</sparkle:minimumSystemVersion>
              <enclosure url="https://releases.projectprism.app/macos/Prism-1.0.0-alpha.1-arm64.dmg" length="48000000" type="application/octet-stream" sparkle:edSignature="YWxwaGExU2lnbmF0dXJlMTIzNA==" />
            </item>
            <item>
              <title>Version 1.0.0</title>
              <sparkle:version>110</sparkle:version>
              <sparkle:shortVersionString>1.0.0</sparkle:shortVersionString>
              <sparkle:minimumSystemVersion>14.0</sparkle:minimumSystemVersion>
              <enclosure url="https://releases.projectprism.app/macos/Prism-1.0.0-arm64.dmg" length="49152000" type="application/octet-stream" sparkle:edSignature="c3RhYmxlMVNpZ25hdHVyZTU2Nzg=" />
            </item>
          </channel>
        </rss>
        """

        let controller = SparkleUpdateController()
        let parsed = try SparkleUpdateController.parseAppcast(xmlData: Data(mixedAppcastXML.utf8))
        #expect(parsed.validItems.count == 2)
        #expect(parsed.rejectedItemCount == 2)

        // Installed 1.0.0-alpha.1 should be offered 1.0.0 (NOT 9.9.9 HTTP or 5.0.0 unsigned).
        let upgradeResult = try controller.checkForUpdates(
            fromAppcastXML: mixedAppcastXML,
            currentVersion: "1.0.0-alpha.1",
            currentBuild: "100",
            currentOSVersion: "14.5"
        )
        switch upgradeResult {
        case .updateAvailable(let item, let rejectedCount):
            #expect(item.shortVersionString == "1.0.0")
            #expect(item.version == "110")
            #expect(item.downloadURL.scheme == "https")
            #expect(item.edSignature == "c3RhYmxlMVNpZ25hdHVyZTU2Nzg=")
            #expect(item.contentLength == 49_152_000)
            #expect(rejectedCount == 2)
        default:
            Issue.record("Expected updateAvailable(1.0.0), got \(upgradeResult)")
        }

        // Installed 1.0.0 build 110 should report upToDate.
        let upToDateResult = try controller.checkForUpdates(
            fromAppcastXML: mixedAppcastXML,
            currentVersion: "1.0.0",
            currentBuild: "110",
            currentOSVersion: "14.5"
        )
        switch upToDateResult {
        case .upToDate(let current, let latest, let rejectedCount):
            #expect(current == "1.0.0")
            #expect(latest?.shortVersionString == "1.0.0")
            #expect(rejectedCount == 2)
        default:
            Issue.record("Expected upToDate, got \(upToDateResult)")
        }

        // Async feed check rejects non-HTTPS SUFeedURL and accepts HTTPS via injected fetcher.
        let asyncController = SparkleUpdateController(feedDataFetcher: { _ in
            (Data(mixedAppcastXML.utf8), 200)
        })
        let insecureFeedURL = try #require(URL(string: "http://releases.projectprism.app/appcast.xml"))
        do {
            _ = try await asyncController.checkForUpdates(
                fromFeedURL: insecureFeedURL,
                currentVersion: "1.0.0-alpha.1"
            )
            Issue.record("Expected non-HTTPS feed URL to throw insecureFeedURL")
        } catch let error as SparkleUpdateError {
            #expect(error == .insecureFeedURL("http://releases.projectprism.app/appcast.xml"))
        }

        let secureFeedURL = try #require(URL(string: "https://releases.projectprism.app/appcast.xml"))
        let fetchedResult = try await asyncController.checkForUpdates(
            fromFeedURL: secureFeedURL,
            currentVersion: "1.0.0-alpha.1",
            currentBuild: "100",
            currentOSVersion: "14.5"
        )
        if case .updateAvailable(let item, _) = fetchedResult {
            #expect(item.shortVersionString == "1.0.0")
        } else {
            Issue.record("Expected async HTTPS feed check to report 1.0.0 available")
        }
    }

    // MARK: - 3. Sprint 3 Hardening Regressions (3 Non-Blocking Items Resolved)

    @Test("Sprint 3 Hardening #1: Concurrent windows sharing persistent dataDir write isolated per-window hibernation snapshot files")
    func multiWindowHibernationSnapshotsAreIsolatedPerWindow() throws {
        _ = NSApplication.shared
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("prism-multiwin-hib-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let sharedCore = PrismCoreService(dataDir: tempDir.path)
        let windowA = BrowserWindowController(
            coreService: sharedCore,
            initialURL: "https://alpha.example.com/active"
        )
        let windowB = BrowserWindowController(
            coreService: sharedCore,
            initialURL: "https://beta.example.com/active"
        )
        defer {
            windowA.performCleanupOnClose()
            windowB.performCleanupOnClose()
        }

        let storeURLA = windowA.tabManager.hibernationStoreURL
        let storeURLB = windowB.tabManager.hibernationStoreURL
        #expect(storeURLA != storeURLB)
        #expect(storeURLA.lastPathComponent == TabManager.hibernationSnapshotFileName(for: windowA.windowID))
        #expect(storeURLB.lastPathComponent == TabManager.hibernationSnapshotFileName(for: windowB.windowID))
        #expect(storeURLA.lastPathComponent.hasPrefix("hibernation-snapshots-"))
        #expect(storeURLB.lastPathComponent.hasPrefix("hibernation-snapshots-"))

        let bgTabA = windowA.tabManager.createTab(url: "https://alpha.example.com/draft", select: false)
        bgTabA.setScrollOffset(x: 10, y: 420)
        bgTabA.setFormStateJSON(#"{"note":"Window A draft"}"#)

        let bgTabB = windowB.tabManager.createTab(url: "https://beta.example.com/draft", select: false)
        bgTabB.setScrollOffset(x: 20, y: 880)
        bgTabB.setFormStateJSON(#"{"note":"Window B draft"}"#)

        // Hibernate background tabs in BOTH windows against the same persistent dataDir.
        let recA = try #require(bgTabA.hibernate(using: windowA.tabManager.hibernationCoordinator))
        let recB = try #require(bgTabB.hibernate(using: windowB.tabManager.hibernationCoordinator))
        #expect(recA.tabId == bgTabA.id)
        #expect(recB.tabId == bgTabB.id)

        // Reload each file directly from disk to prove neither window overwrote the other's snapshot file.
        let diskStoreA = TabHibernationStore(storageURL: storeURLA)
        let diskStoreB = TabHibernationStore(storageURL: storeURLB)
        #expect(try #require(diskStoreA.record(for: bgTabA.id)).nonSensitiveFormJson == #"{"note":"Window A draft"}"#)
        #expect(diskStoreA.record(for: bgTabB.id) == nil)
        #expect(try #require(diskStoreB.record(for: bgTabB.id)).nonSensitiveFormJson == #"{"note":"Window B draft"}"#)
        #expect(diskStoreB.record(for: bgTabA.id) == nil)

        // Waking both tabs restores their respective scroll offsets & non-sensitive drafts cleanly.
        _ = windowA.tabManager.selectTab(id: bgTabA.id)
        _ = windowB.tabManager.selectTab(id: bgTabB.id)
        #expect(bgTabA.isHibernated == false)
        #expect(bgTabB.isHibernated == false)
        let wokenHandleA = try #require(bgTabA.cefHost)
        let wokenHandleB = try #require(bgTabB.cefHost)
        var snapA = prism_cef_host_capture_snapshot(wokenHandleA)
        var snapB = prism_cef_host_capture_snapshot(wokenHandleB)
        #expect(snapA.scroll_y == 420)
        #expect(snapB.scroll_y == 880)
        let formA = withUnsafePointer(to: &snapA) { String(cString: prism_cef_snapshot_form_json($0)) }
        let formB = withUnsafePointer(to: &snapB) { String(cString: prism_cef_snapshot_form_json($0)) }
        #expect(formA == #"{"note":"Window A draft"}"#)
        #expect(formB == #"{"note":"Window B draft"}"#)
    }

    @Test("Sprint 3 Hardening #2: Waking a hibernated tab resets per-host blocked baseline so the very first post-wake ad block increments UI count")
    func postWakeFirstAdBlockImmediatelyIncrementsCount() throws {
        _ = NSApplication.shared
        let coreService = PrismCoreService(dataDir: ":memory:")
        let windowController = BrowserWindowController(
            coreService: coreService,
            initialURL: "https://news.example.com/article"
        )
        defer { windowController.performCleanupOnClose() }

        let targetTab = try #require(windowController.tabManager.activeTab)

        // Block 2 real ads BEFORE hibernation -> blockedCount == 2.
        let pre1 = targetTab.evaluateSubresourceRequest(
            requestURL: "https://googleads.g.doubleclick.net/pagead/ads?slot=pre1",
            resourceType: "script"
        )
        let pre2 = targetTab.evaluateSubresourceRequest(
            requestURL: "https://pagead2.googlesyndication.com/pagead/js/adsbygoogle.js",
            resourceType: "script"
        )
        #expect(pre1.block == true)
        #expect(pre2.block == true)
        #expect(targetTab.blockedCount == 2)
        #expect(windowController.toolbarView.displayedShieldBlockedCount == 2)

        // Open a second tab so `targetTab` can hibernate cleanly.
        _ = windowController.tabManager.createTab(url: "https://other.example.com", select: true)
        #expect(targetTab.hibernate(using: windowController.tabManager.hibernationCoordinator) != nil)
        #expect(targetTab.isHibernated == true)
        #expect(targetTab.cefHost == nil)
        // Cumulative blockedCount must remain preserved while hibernated.
        #expect(targetTab.blockedCount == 2)

        // Select `targetTab` to wake it with a brand-new CefHost (whose C++ counter starts at 0).
        _ = windowController.tabManager.selectTab(id: targetTab.id)
        #expect(targetTab.isHibernated == false)
        #expect(targetTab.cefHost != nil)
        #expect(targetTab.blockedCount == 2)
        #expect(windowController.toolbarView.displayedShieldBlockedCount == 2)

        // Fire the VERY FIRST ad request after wake: must immediately increment from 2 -> 3!
        let post1 = targetTab.evaluateSubresourceRequest(
            requestURL: "https://googleads.g.doubleclick.net/pagead/ads?slot=post1",
            resourceType: "script"
        )
        #expect(post1.block == true)
        #expect(targetTab.blockedCount == 3)
        #expect(windowController.toolbarView.displayedShieldBlockedCount == 3)
        #expect(windowController.tabManager.blockedCountForSite(origin: targetTab.currentOrigin) == 3)

        // Second post-wake ad request increments 3 -> 4 accurately.
        let post2 = targetTab.evaluateSubresourceRequest(
            requestURL: "https://www.youtube.com/api/stats/ads?adformat=15_2_1",
            resourceType: "xhr"
        )
        #expect(post2.block == true)
        #expect(targetTab.blockedCount == 4)
        #expect(windowController.toolbarView.displayedShieldBlockedCount == 4)
    }

    @Test("Sprint 3 Hardening #3: BrowserWindowController detaches CefHost from DualTargetCdpBridge BEFORE hibernation or tab close teardown")
    func browserWindowDetachesCefHostBeforeHibernationAndTabClose() throws {
        _ = NSApplication.shared
        let coreService = PrismCoreService(dataDir: ":memory:")
        let windowController = BrowserWindowController(
            coreService: coreService,
            initialURL: "https://docs.example.com/primary"
        )
        defer { windowController.performCleanupOnClose() }

        let tabA = windowController.tabManager.createTab(url: "https://docs.example.com/tab-a", select: false)
        let tabB = windowController.tabManager.createTab(url: "https://docs.example.com/tab-b", select: false)

        // Attach CDP observers on both tabA and tabB via real Hook 3 dispatch.
        _ = try windowController.dualTargetCdpBridge.getFullAXTree(targetID: tabA.targetID)
        _ = try windowController.dualTargetCdpBridge.getFullAXTree(targetID: tabB.targetID)

        let handleA = try #require(tabA.cefHost)
        let handleB = try #require(tabB.cefHost)
        let addrA = UInt(bitPattern: handleA)
        let addrB = UInt(bitPattern: handleB)

        var detachCallbacks: [(address: UInt, tabID: UUID, hostStillLiveDuringDetach: Bool)] = []
        windowController.onDidDetachCefHost = { handle, tabID in
            let stillLive = !prism_cef_host_is_torn_down(handle)
            detachCallbacks.append((UInt(bitPattern: handle), tabID, stillLive))
        }

        // 1. Hibernate tabA: `detachHost(handleA)` MUST fire before `prism_cef_host_destroy`.
        #expect(tabA.hibernate(using: windowController.tabManager.hibernationCoordinator) != nil)
        #expect(windowController.detachedCefHostAddresses.contains(addrA))
        #expect(detachCallbacks.contains { $0.address == addrA && $0.tabID == tabA.id })

        // 2. Close tabB: `detachHost(handleB)` MUST fire while `handleB` is still valid prior to destroy.
        #expect(windowController.tabManager.closeTab(id: tabB.id) == true)
        #expect(windowController.detachedCefHostAddresses.contains(addrB))
        let closeEvent = try #require(detachCallbacks.first { $0.address == addrB && $0.tabID == tabB.id })
        #expect(closeEvent.hostStillLiveDuringDetach == true)
    }

    // MARK: - 4. Real Cross-Language Swift -> Rust `prism-mcp-server` Child Process E2E

    @Test("Real Swift -> prism-mcp-server 127.0.0.1 HTTP E2E: 401 without token, Keychain sync, initialize, 6 tools/list, prism_list_targets, Zero-AI ERR_ZERO_AI_DOMAIN, clean shutdown")
    func realCrossLanguageSwiftToPrismMcpServerHttpE2E() async throws {
        let keychainBackend = InMemoryTestKeychainBackend()
        let keychainStore = PrismKeychainStore(backend: keychainBackend)
        let controller = LocalMcpServerController(keychainStore: keychainStore)
        defer { controller.stop() }

        let status = try await controller.startHttpServer(
            port: 0,
            dataDir: ":memory:",
            zeroAiConfigPath: PrismCoreService.defaultZeroAiConfigPath(),
            seedDemoTargets: true,
            startupTimeoutSeconds: 10.0
        )

        #expect(controller.isRunning == true)
        #expect(status.boundAddress.hasPrefix("127.0.0.1:"))
        #expect(status.endpointURL.absoluteString == "http://\(status.boundAddress)/mcp")
        #expect(status.pid > 0)
        #expect(controller.keychainSyncSucceeded == true)

        // Verify strict 0600 permissions on token file and RedactedSecretValue sync to Keychain.
        let tokenAttrs = try FileManager.default.attributesOfItem(atPath: status.tokenFilePath)
        let tokenPerms = try #require(tokenAttrs[.posixPermissions] as? NSNumber).intValue
        #expect((tokenPerms & 0o777) == 0o600)

        let redactedToken = try controller.readBearerToken()
        #expect(String(describing: redactedToken) == RedactedSecretValue.redactedPlaceholder)
        let keychainToken = try #require(try keychainStore.getSecret(for: .localMcpBearerToken))
        #expect(keychainToken == redactedToken)
        let bearerHeader = "Bearer \(redactedToken.exposeUTF8String())"

        let sessionConfig = URLSessionConfiguration.ephemeral
        sessionConfig.timeoutIntervalForRequest = 5
        let session = URLSession(configuration: sessionConfig)
        defer { session.finishTasksAndInvalidate() }

        func postRpc(
            payload: [String: Any],
            authorization: String?
        ) async throws -> (statusCode: Int, body: Data) {
            var request = URLRequest(url: status.endpointURL)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            if let authorization {
                request.setValue(authorization, forHTTPHeaderField: "Authorization")
            }
            request.httpBody = try JSONSerialization.data(withJSONObject: payload, options: [])
            let (data, response) = try await session.data(for: request)
            let http = try #require(response as? HTTPURLResponse)
            return (http.statusCode, data)
        }

        let initPayload: [String: Any] = [
            "jsonrpc": "2.0",
            "id": 1,
            "method": "initialize",
            "params": [
                "protocolVersion": "2025-03-26",
                "capabilities": [:],
                "clientInfo": ["name": "PrismSwiftE2E", "version": "1.0.0"],
            ],
        ]

        // 1. Missing Authorization header MUST fail closed with 401 Unauthorized.
        let unauthResp = try await postRpc(payload: initPayload, authorization: nil)
        #expect(unauthResp.statusCode == 401)

        // 2. Wrong Bearer token MUST fail closed with 401 Unauthorized.
        let wrongTokenResp = try await postRpc(
            payload: initPayload,
            authorization: "Bearer wrong-token-must-be-rejected"
        )
        #expect(wrongTokenResp.statusCode == 401)

        // 3. Valid Bearer token: `initialize` succeeds with 200.
        let initResp = try await postRpc(payload: initPayload, authorization: bearerHeader)
        #expect(initResp.statusCode == 200)
        let initJSON = try #require(try JSONSerialization.jsonObject(with: initResp.body) as? [String: Any])
        let initResult = try #require(initJSON["result"] as? [String: Any])
        let serverInfo = try #require(initResult["serverInfo"] as? [String: Any])
        #expect((serverInfo["name"] as? String)?.isEmpty == false)

        // 4. `tools/list`: MUST expose exactly the 6 contract tools and ZERO security policy mutation tool.
        let listToolsResp = try await postRpc(
            payload: [
                "jsonrpc": "2.0",
                "id": 2,
                "method": "tools/list",
                "params": [:],
            ],
            authorization: bearerHeader
        )
        #expect(listToolsResp.statusCode == 200)
        let toolsJSON = try #require(try JSONSerialization.jsonObject(with: listToolsResp.body) as? [String: Any])
        let toolsResult = try #require(toolsJSON["result"] as? [String: Any])
        let toolsArray = try #require(toolsResult["tools"] as? [[String: Any]])
        let toolNames = Set(toolsArray.compactMap { $0["name"] as? String })
        let expectedToolNames: Set<String> = [
            "prism_list_targets",
            "prism_read_page",
            "prism_act",
            "prism_sidepanel_control",
            "prism_shields_control",
            "prism_run_dsl",
        ]
        #expect(toolsArray.count == 6)
        #expect(toolNames == expectedToolNames)
        #expect(!toolNames.contains("update_security_policy"))

        // 5. `prism_list_targets`: confirms seeded guide tab and Zero-AI banking tab.
        let listTargetsResp = try await postRpc(
            payload: [
                "jsonrpc": "2.0",
                "id": 3,
                "method": "tools/call",
                "params": [
                    "name": "prism_list_targets",
                    "arguments": [:],
                ],
            ],
            authorization: bearerHeader
        )
        #expect(listTargetsResp.statusCode == 200)
        let listTargetsText = try Self.extractMcpToolText(from: listTargetsResp.body)
        let targetsPayload = try #require(
            try JSONSerialization.jsonObject(with: Data(listTargetsText.utf8)) as? [String: Any]
        )
        let targetsList = try #require(targetsPayload["targets"] as? [[String: Any]])
        let guideTarget = try #require(targetsList.first { ($0["url"] as? String)?.contains("projectprism.test") == true })
        let bankTarget = try #require(targetsList.first { ($0["url"] as? String)?.contains("chase.com") == true })
        #expect(guideTarget["is_zero_ai_blocked"] as? Bool == false)
        #expect(bankTarget["is_zero_ai_blocked"] as? Bool == true)

        let guideTargetID = try #require(guideTarget["target_id"] as? String)
        let bankTargetID = try #require(bankTarget["target_id"] as? String)

        // 6. `prism_read_page` on normal page succeeds; Zero-AI banking page hard-blocks with `ERR_ZERO_AI_DOMAIN`.
        let normalReadResp = try await postRpc(
            payload: [
                "jsonrpc": "2.0",
                "id": 4,
                "method": "tools/call",
                "params": [
                    "name": "prism_read_page",
                    "arguments": [
                        "target_id": guideTargetID,
                        "mode": "reader",
                    ],
                ],
            ],
            authorization: bearerHeader
        )
        #expect(normalReadResp.statusCode == 200)
        let normalReadJSON = try #require(try JSONSerialization.jsonObject(with: normalReadResp.body) as? [String: Any])
        let normalReadResult = try #require(normalReadJSON["result"] as? [String: Any])
        #expect((normalReadResult["isError"] as? Bool ?? false) == false)

        let zeroAiReadResp = try await postRpc(
            payload: [
                "jsonrpc": "2.0",
                "id": 5,
                "method": "tools/call",
                "params": [
                    "name": "prism_read_page",
                    "arguments": [
                        "target_id": bankTargetID,
                        "mode": "reader",
                    ],
                ],
            ],
            authorization: bearerHeader
        )
        #expect(zeroAiReadResp.statusCode == 200)
        let zeroAiRawString = String(decoding: zeroAiReadResp.body, as: UTF8.self)
        #expect(zeroAiRawString.contains("ERR_ZERO_AI_DOMAIN"))
        let zeroAiJSON = try #require(try JSONSerialization.jsonObject(with: zeroAiReadResp.body) as? [String: Any])
        if let zeroAiResult = zeroAiJSON["result"] as? [String: Any] {
            #expect(zeroAiResult["isError"] as? Bool == true)
        } else {
            #expect(zeroAiJSON["error"] != nil)
        }

        // 7. Stopping controller cleanly terminates child process and clears state (no zombie process).
        let childPid = status.pid
        controller.stop()
        #expect(controller.isRunning == false)
        #expect(controller.boundAddress == nil)
        #expect(controller.tokenFilePath == nil)
        // `kill(pid, 0)` returns -1 with ESRCH once process is reaped.
        let probe = Darwin.kill(childPid, 0)
        #expect(probe != 0)
    }

    // MARK: - 5. SettingsViewModel & SettingsView Integration (Local MCP + Data Migration Tabs)

    @Test("SettingsViewModel integrates Local MCP start/stop + zero-plaintext-token pasteboard copy and BrowserMigrationCoordinator import + Safari permission guidance")
    func settingsViewModelLocalMcpAndMigrationIntegration() async throws {
        _ = NSApplication.shared

        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("prism-settings-s4-\(UUID().uuidString)", isDirectory: true)
        let dataDir = tempRoot.appendingPathComponent("core-data", isDirectory: true)
        let fakeHome = tempRoot.appendingPathComponent("fake-home", isDirectory: true)
        let chromeDefaultDir = fakeHome
            .appendingPathComponent("Library/Application Support/Google/Chrome/Default", isDirectory: true)
        let safariDir = fakeHome.appendingPathComponent("Library/Safari", isDirectory: true)
        let safariBookmarksURL = safariDir.appendingPathComponent("Bookmarks.plist")

        defer {
            // Restore permissions before deleting temp tree so cleanup never fails.
            try? FileManager.default.setAttributes(
                [.posixPermissions: NSNumber(value: Int16(0o600))],
                ofItemAtPath: safariBookmarksURL.path
            )
            try? FileManager.default.removeItem(at: tempRoot)
        }

        try FileManager.default.createDirectory(at: chromeDefaultDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: safariDir, withIntermediateDirectories: true)

        // Seed real Chrome Bookmarks JSON (2 valid + 1 duplicate + 1 unsafe javascript: URL).
        let chromeBookmarksJSON = """
        {
          "roots": {
            "bookmark_bar": {
              "children": [
                { "type": "url", "name": "Swift.org", "url": "https://www.swift.org/", "date_added": "13350000000000000" },
                { "type": "url", "name": "Swift Duplicate", "url": "https://www.swift.org/", "date_added": "13350000000000001" },
                { "type": "url", "name": "Unsafe JS", "url": "javascript:alert(1)", "date_added": "13350000000000002" },
                { "type": "url", "name": "Project Prism", "url": "https://projectprism.example.com/docs", "date_added": "13350000000000003" }
              ],
              "name": "Bookmarks Bar",
              "type": "folder"
            }
          },
          "version": 1
        }
        """
        try chromeBookmarksJSON.write(
            to: chromeDefaultDir.appendingPathComponent("Bookmarks"),
            atomically: true,
            encoding: .utf8
        )

        // Seed unreadable Safari Bookmarks.plist (`chmod 000`) to verify graceful permission guidance.
        try Data("unreadable".utf8).write(to: safariBookmarksURL)
        try FileManager.default.setAttributes(
            [.posixPermissions: NSNumber(value: Int16(0o000))],
            ofItemAtPath: safariBookmarksURL.path
        )

        let coreService = PrismCoreService(dataDir: dataDir.path)
        let keychainStore = PrismKeychainStore(backend: InMemoryTestKeychainBackend())
        let authGate = LocalAuthGate(evaluator: StubHumanAuthEvaluator(outcome: .authenticated))
        let migrationCoordinator = BrowserMigrationCoordinator(
            dataDirectory: dataDir,
            homeDirectory: fakeHome
        )

        let viewModel = SettingsViewModel(
            coreService: coreService,
            keychainStore: keychainStore,
            authGate: authGate,
            preferencesStore: nil,
            migrationCoordinator: migrationCoordinator
        )
        defer { viewModel.stopLocalMcpServer() }

        // 1. Verify SettingsWindowController constructs cleanly with all 5 tabs including `.localMcp` & `.migration`.
        let settingsController = SettingsWindowController(viewModel: viewModel)
        settingsController.viewModel.selectedTab = .localMcp
        #expect(settingsController.viewModel.selectedTab == .localMcp)
        settingsController.viewModel.selectedTab = .migration
        #expect(settingsController.viewModel.selectedTab == .migration)

        // 2. Local MCP Tab: Start real `prism-mcp-server`, verify address/token path, copy JSON, confirm ZERO plaintext token.
        let started = await viewModel.startLocalMcpServer(port: 0, seedDemoTargets: true)
        #expect(started == true)
        #expect(viewModel.isMcpServerRunning == true)
        #expect(viewModel.mcpBoundAddress?.hasPrefix("127.0.0.1:") == true)
        #expect(viewModel.mcpTokenFilePath?.isEmpty == false)

        let liveSecretToken = try viewModel.mcpServerController.readBearerToken().exposeUTF8String()
        #expect(!liveSecretToken.isEmpty)

        viewModel.mcpSelectedClient = .geminiCli
        viewModel.mcpSelectedTransport = .streamableHttp
        let generated = try #require(viewModel.mcpGeneratedConfig)
        #expect(generated.jsonSnippet.contains("127.0.0.1:"))
        #expect(generated.jsonSnippet.contains("${PRISM_MCP_TOKEN}"))
        #expect(!generated.jsonSnippet.contains(liveSecretToken))
        #expect(viewModel.mcpStatusMessage?.contains(liveSecretToken) != true)

        let testPasteboard = NSPasteboard(name: NSPasteboard.Name("com.projectprism.test.mcp.\(UUID().uuidString)"))
        #expect(viewModel.copyGeneratedMcpConfigToPasteboard(testPasteboard) == true)
        let copiedJSON = try #require(testPasteboard.string(forType: .string))
        #expect(copiedJSON == generated.jsonSnippet)
        #expect(!copiedJSON.contains(liveSecretToken))

        viewModel.stopLocalMcpServer()
        #expect(viewModel.isMcpServerRunning == false)

        // 3. Migration Tab: Discover Chrome + Safari profiles, import Chrome cleanly, and surface Safari permission guidance.
        viewModel.refreshMigrationProfiles()
        let chromeProfile = try #require(viewModel.detectedBrowserProfiles.first { $0.browser == .chrome })
        let safariProfile = try #require(viewModel.detectedBrowserProfiles.first { $0.browser == .safari })
        #expect(safariProfile.requiresFullDiskAccess == true)
        #expect(viewModel.safariPermissionGuidance?.contains("完整磁碟取用權限") == true)

        let chromeReport = try #require(await viewModel.migrateProfile(chromeProfile))
        #expect(chromeReport.importedBookmarksCount == 2)
        #expect(chromeReport.deduplicatedBookmarksCount == 1)
        #expect(chromeReport.skippedUnsafeUrlsCount == 1)
        #expect(viewModel.storedMigrationSnapshot.bookmarks.count == 2)
        #expect(viewModel.migrationStatusMessage?.contains("ms") == true)

        // Attempting Safari import under chmod 000 must NOT crash and MUST populate clear Safari permission guidance.
        let safariResult = await viewModel.migrateProfile(safariProfile)
        #expect(safariResult == nil)
        #expect(viewModel.safariPermissionGuidance?.contains("完整磁碟取用權限") == true)
        #expect(viewModel.migrationErrorMessage?.contains("Safari") == true)
    }

    private static func extractMcpToolText(from responseData: Data) throws -> String {
        let root = try #require(try JSONSerialization.jsonObject(with: responseData) as? [String: Any])
        let result = try #require(root["result"] as? [String: Any])
        let content = try #require(result["content"] as? [[String: Any]])
        let first = try #require(content.first)
        return try #require(first["text"] as? String)
    }
}
