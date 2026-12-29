import AppKit
import Combine
import Darwin
import Foundation
import PrismAppCore
import PrismCoreService
import PrismSecurity
import Testing

@Suite("PRD-8 Cross-Platform MCP Configs, Dual-Channel Tunnel & Native Menu Bar Kill Switch Tests", .serialized)
@MainActor
struct RemoteMcpPlatformAndKillSwitchTests {
    private static let remoteEndpoint = "https://prism-gateway.example.com/mcp"

    // MARK: - 1. Five Major Platforms & Codex TOML Config Generation

    @Test("Generates valid Remote HTTPS + OAuth 2.1, OpenAI Secure Tunnel, and Codex TOML for ChatGPT with zero plaintext tokens")
    func chatGPTWebAppAndCodexTomlGeneration() throws {
        let tunnelID = "tun_openai_9a8b7c6d"
        let options = McpClientConfigOptions(
            serverName: "project-prism",
            remoteHttpsEndpointURL: Self.remoteEndpoint,
            openaiTunnelID: tunnelID
        )

        // 1. ChatGPT Web/App Remote Streamable HTTP + OAuth 2.1 + OpenAI Secure MCP Tunnel guidance.
        let remoteConfig = try McpClientConfigGenerator.generate(
            for: .chatGPT,
            transport: .remoteHttpsOAuth,
            options: options
        )
        #expect(remoteConfig.platformGuidance.family == .chatGPT)
        #expect(remoteConfig.platformGuidance.supportsRemoteHttpsOAuth == true)
        #expect(remoteConfig.platformGuidance.supportsOpenAiSecureTunnel == true)
        #expect(remoteConfig.platformGuidance.supportsCodexToml == true)
        #expect(remoteConfig.secondaryConfigPaths.contains("~/.codex/config.toml"))

        let jsonData = try #require(remoteConfig.jsonSnippet.data(using: .utf8))
        let root = try #require(try JSONSerialization.jsonObject(with: jsonData) as? [String: Any])
        let servers = try #require(root["mcpServers"] as? [String: Any])
        let entry = try #require(servers["project-prism"] as? [String: Any])
        #expect(entry["url"] as? String == Self.remoteEndpoint)
        #expect(entry["transport"] as? String == "streamable_http")
        #expect(entry["tunnel_id"] as? String == tunnelID)
        let auth = try #require(entry["auth"] as? [String: Any])
        #expect(auth["type"] as? String == "oauth2.1")
        #expect(auth["pkce"] as? String == "S256")
        #expect(auth["dynamicClientRegistration"] as? Bool == true)
        #expect(remoteConfig.tokenSetupInstruction?.contains(tunnelID) == true)
        #expect(remoteConfig.tokenSetupInstruction?.contains("OpenAI Secure MCP Tunnel") == true)
        #expect(remoteConfig.codexTomlSnippet?.contains("[mcp_servers.project-prism]") == true)

        // 2. ChatGPT Codex Desktop/CLI TOML (`~/.codex/config.toml`) using clean zero-arg `prism-mcp-stdio`.
        let codexToml = try McpClientConfigGenerator.generateCodexToml()
        #expect(codexToml.targetConfigPath == "~/.codex/config.toml")
        #expect(codexToml.tomlSnippet == """
        [mcp_servers.project-prism]
        command = "/Applications/Prism.app/Contents/MacOS/prism-mcp-stdio"
        args = []
        """)
        #expect(!codexToml.tomlSnippet.contains("Bearer"))
        #expect(!codexToml.tomlSnippet.contains("PRISM_MCP_TOKEN"))
        #expect(codexToml.securityNotice.contains("Zero-AI"))

        // 3. Codex TOML with legacy `prism-mcp-server` args & special characters safely escaped (no TOML injection).
        let escapedOptions = McpClientConfigOptions(
            serverName: "prism.dev \"quoted\"",
            executablePath: "/Applications/Prism \"Beta\"/prism-mcp-server",
            dataDir: "/tmp/prism\ninjected",
            enableExtensions: true
        )
        let escapedToml = try McpClientConfigGenerator.generateCodexToml(
            options: escapedOptions,
            preferStandaloneStdio: false
        )
        let lines = escapedToml.tomlSnippet.split(separator: "\n", omittingEmptySubsequences: false)
        #expect(lines.count == 3, "Escaped newline must never break TOML line boundaries")
        #expect(lines[0] == #"[mcp_servers."prism.dev \"quoted\""]"#)
        #expect(lines[1] == #"command = "/Applications/Prism \"Beta\"/prism-mcp-server""#)
        #expect(lines[2].contains(#""/tmp/prism\ninjected""#))

        // 4. Reject unsafe OpenAI tunnel_id values (CLI flag injection / whitespace).
        for badID in ["--inject", "tun bad", "tun;whoami"] {
            #expect(throws: McpClientConfigGeneratorError.self) {
                _ = try McpClientConfigGenerator.generate(
                    for: .chatGPT,
                    transport: .remoteHttpsOAuth,
                    options: McpClientConfigOptions(
                        remoteHttpsEndpointURL: Self.remoteEndpoint,
                        openaiTunnelID: badID
                    )
                )
            }
        }
    }

    @Test("Covers Gemini, Claude, Meta Muse, and Antigravity dual-track configs plus clean zero-arg prism-mcp-stdio")
    func remainingFourMajorPlatformsAndStandaloneStdio() throws {
        let remoteOptions = McpClientConfigOptions(remoteHttpsEndpointURL: Self.remoteEndpoint)

        // 1. Gemini Web / App: Settings -> Connected Apps -> Custom apps -> Add a custom app + mobile auto-sync.
        let geminiRemote = try McpClientConfigGenerator.generate(
            for: .geminiApp,
            transport: .remoteHttpsOAuth,
            options: remoteOptions
        )
        #expect(geminiRemote.platformGuidance.family == .gemini)
        #expect(geminiRemote.targetConfigPath == "Settings → Connected Apps → Custom apps → Add a custom app")
        #expect(geminiRemote.tokenSetupInstruction?.contains("Settings → Connected Apps → Custom apps → Add a custom app") == true)
        #expect(geminiRemote.tokenSetupInstruction?.contains("行動版 Gemini App") == true)
        #expect(geminiRemote.platformGuidance.mobileAutoSyncNote?.contains("自動同步") == true)

        // 2. Claude Web / Desktop / Mobile / Code: Remote Connectors + local claude_desktop_config.json stdio.
        let claudeRemote = try McpClientConfigGenerator.generate(
            for: .claudeDesktop,
            transport: .remoteHttpsOAuth,
            options: remoteOptions
        )
        #expect(claudeRemote.platformGuidance.family == .claude)
        #expect(claudeRemote.targetConfigPath == "~/Library/Application Support/Claude/claude_desktop_config.json")
        #expect(claudeRemote.platformGuidance.remoteRegistrationPath == "Settings → Connectors → Add custom connector")
        #expect(claudeRemote.tokenSetupInstruction?.contains("Settings → Connectors → Add custom connector") == true)
        #expect(claudeRemote.tokenSetupInstruction?.contains("claude_desktop_config.json") == true)

        let claudeCleanStdio = try McpClientConfigGenerator.generateCleanStdio(for: .claudeDesktop)
        let claudeStdioJSON = try #require(
            try JSONSerialization.jsonObject(with: Data(claudeCleanStdio.jsonSnippet.utf8)) as? [String: Any]
        )
        let claudeServers = try #require(claudeStdioJSON["mcpServers"] as? [String: Any])
        let claudeEntry = try #require(claudeServers["project-prism"] as? [String: Any])
        #expect(claudeEntry["command"] as? String == McpClientConfigOptions.defaultStdioBinaryPath)
        #expect(McpClientConfigOptions.defaultStdioBinaryPath == "/Applications/Prism.app/Contents/MacOS/prism-mcp-stdio")
        #expect((claudeEntry["args"] as? [String]) == [])
        #expect(claudeCleanStdio.tokenSetupInstruction == nil)

        // 3. Meta Muse (Web / App / Muse Code): Settings -> Connectors + `~/.muse/settings.json` (`mcp_servers`).
        let museRemote = try McpClientConfigGenerator.generate(
            for: .museCode,
            transport: .remoteHttpsOAuth,
            options: remoteOptions
        )
        #expect(museRemote.platformGuidance.family == .metaMuse)
        #expect(museRemote.targetConfigPath == "~/.muse/settings.json")
        #expect(museRemote.platformGuidance.remoteRegistrationPath == "Settings → Connectors")
        #expect(museRemote.tokenSetupInstruction?.contains("Settings → Connectors") == true)
        #expect(museRemote.tokenSetupInstruction?.contains("~/.muse/settings.json") == true)

        let museJSON = try #require(
            try JSONSerialization.jsonObject(with: Data(museRemote.jsonSnippet.utf8)) as? [String: Any]
        )
        let museServers = try #require(museJSON["mcp_servers"] as? [String: Any])
        let museEntry = try #require(museServers["project-prism"] as? [String: Any])
        #expect(museEntry["url"] as? String == Self.remoteEndpoint)

        // 4. Antigravity (IDE / Desktop 2.0 / CLI `agy`): both `~/.gemini/config/mcp_config.json` and `.agents/mcp_config.json`, stdio + `serverUrl`.
        let agyRemote = try McpClientConfigGenerator.generate(
            for: .antigravity,
            transport: .remoteHttpsOAuth,
            options: remoteOptions
        )
        #expect(agyRemote.platformGuidance.family == .antigravity)
        #expect(agyRemote.targetConfigPath == "~/.gemini/config/mcp_config.json")
        #expect(agyRemote.secondaryConfigPaths.contains(".agents/mcp_config.json"))
        #expect(agyRemote.tokenSetupInstruction?.contains("~/.gemini/config/mcp_config.json") == true)
        #expect(agyRemote.tokenSetupInstruction?.contains(".agents/mcp_config.json") == true)

        let agyRemoteJSON = try #require(
            try JSONSerialization.jsonObject(with: Data(agyRemote.jsonSnippet.utf8)) as? [String: Any]
        )
        let agyServers = try #require(agyRemoteJSON["mcpServers"] as? [String: Any])
        let agyEntry = try #require(agyServers["project-prism"] as? [String: Any])
        #expect(agyEntry["serverUrl"] as? String == Self.remoteEndpoint)

        let agyCleanStdio = try McpClientConfigGenerator.generateCleanStdio(for: .antigravity)
        let agyStdioJSON = try #require(
            try JSONSerialization.jsonObject(with: Data(agyCleanStdio.jsonSnippet.utf8)) as? [String: Any]
        )
        let agyStdioServers = try #require(agyStdioJSON["mcpServers"] as? [String: Any])
        let agyStdioEntry = try #require(agyStdioServers["project-prism"] as? [String: Any])
        #expect(agyStdioEntry["command"] as? String == "/Applications/Prism.app/Contents/MacOS/prism-mcp-stdio")
        #expect((agyStdioEntry["args"] as? [String]) == [])

        // 5. Reject insecure remote HTTPS endpoints (HTTP, loopback, embedded credentials).
        for badRemote in [
            "http://prism.example.com/mcp",
            "https://127.0.0.1:49200/mcp",
            "https://localhost/mcp",
            "https://user:pass@prism.example.com/mcp",
        ] {
            #expect(throws: McpClientConfigGeneratorError.self) {
                _ = try McpClientConfigGenerator.generate(
                    for: .antigravity,
                    transport: .remoteHttpsOAuth,
                    options: McpClientConfigOptions(remoteHttpsEndpointURL: badRemote)
                )
            }
        }
    }

    // MARK: - 2. Dual-Channel Tunnel Provider & Instant Kill Switch

    @Test("RemoteMcpTunnelStatus defaults to cloudflare, validates strict loopback + tunnel IDs, and parses OpenAI tunnel logs")
    func tunnelProviderCompatibilityAndValidation() async throws {
        // Backward compatibility: legacy initializer call without `provider` defaults to `.cloudflare` and `tunnelID == nil`.
        let legacyStatus = RemoteMcpTunnelStatus(
            publicHostname: "demo-123.trycloudflare.com",
            publicMcpEndpoint: "https://demo-123.trycloudflare.com/mcp",
            localTargetAddress: "127.0.0.1:49200",
            pid: 4242,
            executablePath: "/opt/homebrew/bin/cloudflared"
        )
        #expect(legacyStatus.provider == .cloudflare)
        #expect(legacyStatus.tunnelID == nil)

        // OpenAI Secure Tunnel status preserves provider and tunnelID.
        let openAiStatus = RemoteMcpTunnelStatus(
            provider: .openaiSecureTunnel,
            publicHostname: "tun-abc.mcp.openai.example.com",
            publicMcpEndpoint: "https://tun-abc.mcp.openai.example.com/mcp",
            localTargetAddress: "127.0.0.1:49200",
            pid: 5151,
            executablePath: "/usr/local/bin/tunnel-client",
            tunnelID: "tun_abc_123"
        )
        #expect(openAiStatus.provider == .openaiSecureTunnel)
        #expect(openAiStatus.tunnelID == "tun_abc_123")

        // Strict `127.0.0.1:<port>` enforcement across BOTH providers.
        let controller = RemoteMcpTunnelController(
            explicitExecutablePath: "/nonexistent/cloudflared",
            explicitOpenAiExecutablePath: "/nonexistent/tunnel-client"
        )
        for provider in RemoteMcpTunnelProvider.allCases {
            for badTarget in ["0.0.0.0:49200", "192.168.1.5:49200", "127.0.0.1:0", "example.com:443"] {
                do {
                    _ = try await controller.startTunnel(provider: provider, localBindAddress: badTarget)
                    Issue.record("Expected invalidLocalTarget for provider=\(provider.rawValue) target=\(badTarget)")
                } catch let error as RemoteMcpTunnelError {
                    #expect(error == .invalidLocalTarget(badTarget))
                }
            }
        }

        // OpenAI tunnel_id validation rejects CLI flag injection & shell metacharacters.
        #expect(RemoteMcpTunnelController.isValidTunnelID("tun_valid-01") == true)
        #expect(RemoteMcpTunnelController.isValidTunnelID("--flag") == false)
        #expect(RemoteMcpTunnelController.isValidTunnelID("bad;id") == false)
        do {
            _ = try await controller.startOpenAiSecureTunnel(
                localBindAddress: "127.0.0.1:49200",
                tunnelID: "--malicious-flag"
            )
            Issue.record("Expected invalidTunnelID")
        } catch let error as RemoteMcpTunnelError {
            #expect(error == .invalidTunnelID("--malicious-flag"))
        }

        // OpenAI tunnel output parser extracts HTTPS endpoint + tunnel_id and rejects loopback/credentialed URLs.
        let sampleOpenAiLog = """
        INFO tunnel-client started
        INFO tunnel_id=tun_openai_live_42
        INFO public_url=https://relay-42.secure-mcp.example.com/
        """
        let parsed = try #require(RemoteMcpTunnelController.extractOpenAiTunnelEndpoint(from: sampleOpenAiLog))
        #expect(parsed.hostname == "relay-42.secure-mcp.example.com")
        #expect(parsed.publicMcpEndpoint == "https://relay-42.secure-mcp.example.com/mcp")
        #expect(parsed.tunnelID == "tun_openai_live_42")

        #expect(RemoteMcpTunnelController.extractOpenAiTunnelEndpoint(from: "url=https://127.0.0.1:49200/mcp") == nil)
        #expect(RemoteMcpTunnelController.extractOpenAiTunnelEndpoint(from: "url=https://user:secret@evil.example.com/mcp") == nil)
    }

    @Test("Launching simulated Cloudflare & OpenAI tunnel processes and triggering Kill Switch terminates child process and invokes token revocation")
    func dualChannelLaunchAndTriggerKillSwitchTerminatesAndRevokes() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("prism-tunnel-ks-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let fakeCloudflared = tempDir.appendingPathComponent("cloudflared")
        try """
        #!/bin/sh
        echo "INF |  https://prism-test-cf.trycloudflare.com  |" >&2
        while true; do sleep 1; done
        """.write(to: fakeCloudflared, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeCloudflared.path)

        let fakeOpenAiTunnel = tempDir.appendingPathComponent("tunnel-client")
        try """
        #!/bin/sh
        echo "tunnel_id=tun_oa_8899"
        echo "Listening on https://oa-8899.mcp.example.com/mcp"
        while true; do sleep 1; done
        """.write(to: fakeOpenAiTunnel, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeOpenAiTunnel.path)

        let controller = RemoteMcpTunnelController(
            explicitExecutablePath: fakeCloudflared.path,
            explicitOpenAiExecutablePath: fakeOpenAiTunnel.path
        )
        defer { controller.stopAndRevoke() }

        // 1. Start Cloudflare Quick Tunnel, simulate 2 active remote clients, then fire Kill Switch.
        let cfStatus = try await controller.startTunnel(
            provider: .cloudflare,
            localBindAddress: "127.0.0.1:49201",
            startupTimeoutSeconds: 5.0
        )
        #expect(cfStatus.provider == .cloudflare)
        #expect(cfStatus.publicHostname == "prism-test-cf.trycloudflare.com")
        #expect(cfStatus.publicMcpEndpoint == "https://prism-test-cf.trycloudflare.com/mcp")
        #expect(cfStatus.pid > 0)
        #expect(controller.isRunning == true)
        controller.updateActiveRemoteClientCount(2)
        #expect(controller.activeRemoteClientCount == 2)

        var revokeInvocations = 0
        await controller.triggerKillSwitch {
            revokeInvocations += 1
        }
        #expect(revokeInvocations == 1)
        #expect(controller.isRunning == false)
        #expect(controller.status == nil)
        #expect(controller.activeProvider == nil)
        #expect(controller.activeRemoteClientCount == 0)
        #expect(controller.lastKillSwitchTriggeredAt != nil)
        #expect(Darwin.kill(cfStatus.pid, 0) != 0, "Cloudflared child process must be terminated and reaped")

        // 2. Start OpenAI Secure MCP Tunnel, verify tunnelID + provider, then fire Kill Switch via defaultTokenRevoker.
        let oaStatus = try await controller.startTunnel(
            provider: .openaiSecureTunnel,
            localBindAddress: "127.0.0.1:49202",
            tunnelID: "tun_oa_8899",
            startupTimeoutSeconds: 5.0
        )
        #expect(oaStatus.provider == .openaiSecureTunnel)
        #expect(oaStatus.publicHostname == "oa-8899.mcp.example.com")
        #expect(oaStatus.publicMcpEndpoint == "https://oa-8899.mcp.example.com/mcp")
        #expect(oaStatus.tunnelID == "tun_oa_8899")
        #expect(controller.isRunning == true)
        #expect(controller.activeProvider == .openaiSecureTunnel)
        controller.updateActiveRemoteClientCount(3)

        var defaultRevokeCalled = false
        controller.defaultTokenRevoker = {
            defaultRevokeCalled = true
        }
        await controller.triggerKillSwitch()
        #expect(defaultRevokeCalled == true)
        #expect(controller.isRunning == false)
        #expect(controller.status == nil)
        #expect(controller.activeRemoteClientCount == 0)
        #expect(Darwin.kill(oaStatus.pid, 0) != 0, "OpenAI tunnel-client child process must be terminated and reaped")
    }

    // MARK: - 3. Headless Menu Bar Presentation & Native Kill Switch Controller

    @Test("RemoteMcpMenuBarPresentation hides when inactive, exposes red Kill Switch when active, and controller executes Kill Switch cleanly")
    func menuBarPresentationAndHeadlessKillSwitchFlow() async throws {
        // 1. Inactive state MUST be hidden with zero menu items.
        let inactive = RemoteMcpMenuBarPresentation.make(
            isTunnelRunning: false,
            status: nil,
            activeClientCount: 0
        )
        #expect(inactive == .hidden)
        #expect(inactive.isVisible == false)
        #expect(inactive.statusBarTitle.isEmpty)
        #expect(inactive.menuItems.isEmpty)

        // 2. Active OpenAI Secure Tunnel state shows platform/host, active count, copy URL, and red destructive Kill Switch.
        let activeStatus = RemoteMcpTunnelStatus(
            provider: .openaiSecureTunnel,
            publicHostname: "secure-prism.mcp.example.com",
            publicMcpEndpoint: "https://secure-prism.mcp.example.com/mcp",
            localTargetAddress: "127.0.0.1:49205",
            pid: 9001,
            executablePath: "/usr/local/bin/tunnel-client",
            tunnelID: "tun_menu_99"
        )
        let active = RemoteMcpMenuBarPresentation.make(
            isTunnelRunning: true,
            status: activeStatus,
            activeClientCount: 2,
            connectedPlatformName: "ChatGPT"
        )
        #expect(active.isVisible == true)
        #expect(active.statusBarTitle.isEmpty, "Menu bar indicator must be icon-only without occupying horizontal space with long text")
        #expect(active.symbolName == RemoteMcpMenuBarPresentation.defaultSymbolName)
        #expect(active.connectedPlatformLabel.contains("ChatGPT"))
        #expect(active.tooltip.contains("ChatGPT"))
        #expect(active.menuItems.contains { $0.title.contains("ChatGPT") })
        #expect(active.activeConnectionCount == 2)
        #expect(active.publicEndpointURL == "https://secure-prism.mcp.example.com/mcp")
        #expect(active.tunnelID == "tun_menu_99")

        let copyItem = try #require(active.menuItems.first { $0.actionKind == .copyEndpoint })
        #expect(copyItem.isEnabled == true)
        #expect(copyItem.title == RemoteMcpMenuBarPresentation.copyEndpointTitle)

        let killItem = try #require(active.menuItems.first { $0.actionKind == .killSwitch })
        #expect(killItem.isEnabled == true)
        #expect(killItem.isDestructive == true)
        #expect(killItem.title == RemoteMcpMenuBarPresentation.killSwitchTitle)
        #expect(active.menuItems.contains { $0.title.contains("tun_menu_99") })

        // 3. Headless controller (`installSystemStatusBarItem: false`) never touches `NSStatusBar.system`,
        // builds a valid AppKit NSMenu with red-styled Kill Switch, copies endpoint, and triggers Kill Switch + revocation.
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("prism-menubar-ks-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let fakeCloudflared = tempDir.appendingPathComponent("cloudflared")
        try """
        #!/bin/sh
        echo "INF |  https://prism-menubar-live.trycloudflare.com  |" >&2
        while true; do sleep 1; done
        """.write(to: fakeCloudflared, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeCloudflared.path)

        let tunnelController = RemoteMcpTunnelController(explicitExecutablePath: fakeCloudflared.path)
        defer { tunnelController.stopAndRevoke() }

        var oauthRevoked = false
        let menuController = RemoteMcpMenuBarStatusController(
            tunnelController: tunnelController,
            installSystemStatusBarItem: false,
            connectedPlatformName: "Claude Web",
            onRevokeSessionTokens: {
                oauthRevoked = true
            }
        )
        defer { menuController.teardown() }

        #expect(menuController.presentation.isVisible == false)

        let liveStatus = try await tunnelController.startQuickTunnel(
            localBindAddress: "127.0.0.1:49206",
            startupTimeoutSeconds: 5.0
        )
        tunnelController.updateActiveRemoteClientCount(1)
        menuController.syncFromTunnelController()

        #expect(menuController.presentation.isVisible == true)
        #expect(menuController.presentation.publicEndpointURL == "https://prism-menubar-live.trycloudflare.com/mcp")

        // Verify native NSMenu construction with red-accented Kill Switch item.
        let nativeMenu = menuController.buildNativeMenu(for: menuController.presentation)
        let nativeKillItem = try #require(nativeMenu.items.first {
            $0.title == RemoteMcpMenuBarPresentation.killSwitchTitle
        })
        let attributedTitle = try #require(nativeKillItem.attributedTitle)
        let colorAttr = attributedTitle.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor
        #expect(colorAttr == NSColor.systemRed)

        // Verify one-click copy URL into isolated test pasteboard.
        let testPasteboard = NSPasteboard(name: NSPasteboard.Name("com.projectprism.test.menubar.\(UUID().uuidString)"))
        #expect(menuController.copyPublicEndpointToPasteboard(testPasteboard) == true)
        #expect(testPasteboard.string(forType: .string) == "https://prism-menubar-live.trycloudflare.com/mcp")

        // Trigger Kill Switch via menu controller -> kills child process, revokes OAuth tokens, hides menu bar item.
        await menuController.performKillSwitch()
        #expect(oauthRevoked == true)
        #expect(tunnelController.isRunning == false)
        #expect(tunnelController.activeRemoteClientCount == 0)
        #expect(menuController.presentation.isVisible == false)
        #expect(menuController.presentation.menuItems.isEmpty)
        #expect(Darwin.kill(liveStatus.pid, 0) != 0)
    }

    @Test("UnifiedToolbarView renders active Remote MCP indicator as a compact 26x26 pure icon button matching right chrome buttons")
    func toolbarRemoteMcpIndicatorUsesPureCompactIconStyle() throws {
        let hostView = NSView(frame: NSRect(x: 0, y: 0, width: 1200, height: UnifiedToolbarView.toolbarHeight))
        let toolbar = UnifiedToolbarView(frame: hostView.bounds)
        hostView.addSubview(toolbar)
        NSLayoutConstraint.activate([
            toolbar.leadingAnchor.constraint(equalTo: hostView.leadingAnchor),
            toolbar.trailingAnchor.constraint(equalTo: hostView.trailingAnchor),
            toolbar.topAnchor.constraint(equalTo: hostView.topAnchor),
            toolbar.bottomAnchor.constraint(equalTo: hostView.bottomAnchor),
        ])
        hostView.layoutSubtreeIfNeeded()

        #expect(toolbar.isRemoteMcpStatusPillVisible == false)

        toolbar.setRemoteMcpTunnelStatus(
            isActive: true,
            clientCount: 2,
            publicHost: "informed-builds-college-encountered.trycloudflare.com"
        )
        hostView.layoutSubtreeIfNeeded()

        #expect(toolbar.isRemoteMcpStatusPillVisible == true)
        let statusButton = try #require(toolbar.remoteMcpStatusAnchorView as? NSButton)
        #expect(statusButton.title.isEmpty)
        #expect(statusButton.attributedTitle.length == 0)
        #expect(statusButton.image != nil)
        #expect(statusButton.imagePosition == .imageOnly)
        #expect(statusButton.frame.size == toolbar.multiAiRelayAnchorView.frame.size)
        #expect(statusButton.frame.size == NSSize(width: 26, height: 26))
        #expect(statusButton.toolTip?.contains("informed-builds-college-encountered.trycloudflare.com") == true)
        #expect(statusButton.toolTip?.contains("2") == true)

        toolbar.setRemoteMcpTunnelStatus(isActive: false)
        #expect(toolbar.isRemoteMcpStatusPillVisible == false)
    }

    @Test("Cloudflare Named Tunnel fixed-domain launch passes TUNNEL_TOKEN strictly via env (zero argv exposure) and preserves state across stopProcessOnly")
    func fixedDomainNamedCloudflareTunnelPassesTokenViaEnvAndSupportsPersistentReconnect() async throws {
        #expect(RemoteMcpTunnelController.normalizePublicHostname("https://MCP.Example.COM/mcp") == "mcp.example.com")
        #expect(RemoteMcpTunnelController.isValidPublicHostname("mcp.example.com") == true)
        #expect(RemoteMcpTunnelController.isValidPublicHostname("*.example.com") == false)
        #expect(RemoteMcpTunnelController.isValidPublicHostname("127.0.0.1") == false)
        #expect(RemoteMcpTunnelController.isValidPublicHostname("localhost") == false)
        #expect(RemoteMcpTunnelController.isValidPublicHostname("mcp.example.com:443") == false)

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("prism-fixed-tunnel-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let argsCaptureFile = tempDir.appendingPathComponent("argv.txt")
        let tokenPresentFile = tempDir.appendingPathComponent("token_present.txt")
        let fakeCloudflared = tempDir.appendingPathComponent("cloudflared")
        let script = """
        #!/bin/sh
        echo "$@" > "\(argsCaptureFile.path)"
        if [ "$TUNNEL_TOKEN" = "cf_secret_named_tunnel_tok_98765" ]; then
          echo "ENV_OK" > "\(tokenPresentFile.path)"
        else
          echo "ENV_MISSING" >&2
          exit 2
        fi
        echo "INF Registered tunnel connection connIndex=0 event=0 ip=198.41.192.167 location=nrt01" >&2
        while true; do sleep 1; done
        """
        try script.write(to: fakeCloudflared, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeCloudflared.path)

        var revokedCalled = false
        let controller = RemoteMcpTunnelController(explicitExecutablePath: fakeCloudflared.path)
        controller.defaultTokenRevoker = { revokedCalled = true }
        defer { controller.stopProcessOnly() }

        let status = try await controller.startNamedCloudflareTunnel(
            localBindAddress: "127.0.0.1:49200",
            publicHostname: "https://mcp.prism-fixed.test/mcp",
            tunnelToken: "cf_secret_named_tunnel_tok_98765",
            startupTimeoutSeconds: 5.0
        )

        #expect(status.provider == .cloudflare)
        #expect(status.publicHostname == "mcp.prism-fixed.test")
        #expect(status.publicMcpEndpoint == "https://mcp.prism-fixed.test/mcp")
        #expect(status.isFixedDomain == true)
        #expect(controller.isRunning == true)

        let capturedArgv = try String(contentsOf: argsCaptureFile, encoding: .utf8)
        #expect(capturedArgv.contains("tunnel"))
        #expect(capturedArgv.contains("run"))
        #expect(!capturedArgv.contains("cf_secret_named_tunnel_tok_98765"), "Tunnel token MUST NOT appear in CLI argv")
        let envCheck = try String(contentsOf: tokenPresentFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(envCheck == "ENV_OK")

        // Normal shutdown (`stopProcessOnly`) terminates the child without triggering OAuth token revocation.
        controller.stopProcessOnly()
        #expect(revokedCalled == false)
        #expect(controller.isRunning == false)
        #expect(Darwin.kill(status.pid, 0) != 0)
    }

    @Test("SettingsViewModel persists fixed-domain preferences & Keychain token without triggering Combine RunLoop feedback loops")
    func settingsViewModelFixedDomainPersistenceAndZeroCpuFeedbackLoopRegression() async throws {
        let suiteName = "com.projectprism.test.fixedmcp.\(UUID().uuidString)"
        let prefs = try #require(UserDefaults(suiteName: suiteName))
        defer { prefs.removePersistentDomain(forName: suiteName) }

        let keychain = PrismKeychainStore(backend: InMemoryTestKeychainBackend())
        let zeroAiURL = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .deletingLastPathComponent()
            .appendingPathComponent("contracts/security/zero_ai_domains.toml")
        let coreService = PrismCoreService(
            dataDir: ":memory:",
            zeroAiConfigPath: zeroAiURL.path
        )
        let isolatedServerController = LocalMcpServerController(keychainStore: keychain)
        let vm = SettingsViewModel(
            coreService: coreService,
            keychainStore: keychain,
            preferencesStore: prefs,
            mcpServerController: isolatedServerController
        )

        // Default fixed mode MUST be Project Prism's zero-config free official relay with a permanent device URL.
        #expect(vm.remoteMcpFixedMode == .officialFreeRelay)
        #expect(vm.officialRelayEndpointURL.hasPrefix("https://prism-mcp-relay.gjellerup1857.workers.dev/d/d_"))
        #expect(vm.officialRelayEndpointURL.hasSuffix("/mcp"))
        #expect(vm.effectiveRemoteMcpFixedEndpoint == vm.officialRelayEndpointURL)
        #expect(try keychain.hasSecret(for: .prismOfficialRelaySecret) == true)

        // Switching to custom Cloudflare domain persists fixed hostname & Keychain token cleanly.
        vm.setRemoteMcpFixedMode(.customCloudflareDomain)
        vm.remoteMcpFixedHostnameInput = "https://prism-mcp.example.org/mcp"
        vm.remoteMcpFixedPortInput = "49210"
        vm.setRemoteMcpAutoStartOnLaunch(true)
        #expect(vm.saveRemoteMcpFixedDomainSettings() == true)
        #expect(vm.remoteMcpFixedHostnameInput == "prism-mcp.example.org")
        #expect(vm.effectiveRemoteMcpFixedEndpoint == "https://prism-mcp.example.org/mcp")

        vm.remoteMcpTunnelTokenDraft = "eyJhIjoiZml4ZWQtdGVzdC10b2tlbiJ9"
        #expect(vm.saveCloudflareNamedTunnelToken() == true)
        #expect(vm.remoteMcpTunnelTokenDraft.isEmpty, "Plaintext draft must be cleared immediately after Keychain save")
        #expect(vm.isCloudflareTunnelTokenConfigured == true)

        // Verify both secrets live ONLY in Keychain and never leak into UserDefaults.
        let persistedPrefs = RemoteMcpFixedDomainPreferences.load(from: prefs)
        #expect(persistedPrefs.mode == .customCloudflareDomain)
        #expect(persistedPrefs.fixedHostname == "prism-mcp.example.org")
        #expect(persistedPrefs.fixedLocalPort == 49210)
        #expect(persistedPrefs.autoStartOnLaunch == true)
        let allDefaultsText = String(describing: prefs.dictionaryRepresentation())
        #expect(!allDefaultsText.contains("eyJhIjoiZml4ZWQtdGVzdC10b2tlbiJ9"))
        if let officialSecret = try keychain.getSecret(for: .prismOfficialRelaySecret)?.exposeUTF8String() {
            #expect(!allDefaultsText.contains(officialSecret))
        }
        #expect(try keychain.hasSecret(for: .cloudflareNamedTunnelToken) == true)

        // Re-loading identity with the same UserDefaults + Keychain MUST preserve the exact same permanent device URL.
        let (reloadedIdentity, _) = try PrismOfficialRelayIdentity.loadOrCreate(
            userDefaults: prefs,
            keychainStore: keychain
        )
        #expect(reloadedIdentity.publicMcpEndpointURL == vm.officialRelayEndpointURL)

        // Regression test for the 98% CPU Combine RunLoop feedback loop:
        // Yield the main RunLoop for 150ms and verify `objectWillChange` stays completely quiet (no runaway loop).
        var changeEvents = 0
        let cancellable = vm.objectWillChange.sink {
            changeEvents += 1
        }
        defer { cancellable.cancel() }

        try await Task.sleep(for: .milliseconds(150))
        #expect(changeEvents <= 2, "SettingsViewModel must not self-trigger a Combine RunLoop redraw loop (observed \(changeEvents) events)")
    }
}
