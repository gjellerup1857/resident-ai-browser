import Foundation

/// High-level platform family grouping for Project Prism's cross-platform MCP ecosystem.
public enum McpPlatformFamily: String, CaseIterable, Identifiable, Sendable {
    case chatGPT = "chatgpt"
    case gemini = "gemini"
    case claude = "claude"
    case metaMuse = "meta_muse"
    case antigravity = "antigravity"
    case cursor = "cursor"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .chatGPT:
            return "ChatGPT（網頁版 / App / Codex）"
        case .gemini:
            return "Gemini（網頁版 / 行動 App / CLI）"
        case .claude:
            return "Claude（網頁版 / Desktop / Mobile / Code）"
        case .metaMuse:
            return "Meta Muse（網頁版 / App / Muse Code）"
        case .antigravity:
            return "Antigravity（IDE / Desktop 2.0 / CLI agy）"
        case .cursor:
            return "Cursor"
        }
    }
}

/// Output format for generated MCP configuration snippets.
public enum McpConfigFormat: String, Sendable, Equatable {
    case json = "json"
    case toml = "toml"
}

/// Structured cross-platform setup metadata surfaced to Settings UI and documentation.
public struct McpPlatformGuidance: Sendable, Equatable {
    public let family: McpPlatformFamily
    public let supportedSurfaces: [String]
    public let remoteRegistrationPath: String?
    public let localConfigPaths: [String]
    public let supportsRemoteHttpsOAuth: Bool
    public let supportsOpenAiSecureTunnel: Bool
    public let supportsLocalStdio: Bool
    public let supportsCodexToml: Bool
    public let mobileAutoSyncNote: String?

    public init(
        family: McpPlatformFamily,
        supportedSurfaces: [String],
        remoteRegistrationPath: String?,
        localConfigPaths: [String],
        supportsRemoteHttpsOAuth: Bool,
        supportsOpenAiSecureTunnel: Bool,
        supportsLocalStdio: Bool,
        supportsCodexToml: Bool,
        mobileAutoSyncNote: String?
    ) {
        self.family = family
        self.supportedSurfaces = supportedSurfaces
        self.remoteRegistrationPath = remoteRegistrationPath
        self.localConfigPaths = localConfigPaths
        self.supportsRemoteHttpsOAuth = supportsRemoteHttpsOAuth
        self.supportsOpenAiSecureTunnel = supportsOpenAiSecureTunnel
        self.supportsLocalStdio = supportsLocalStdio
        self.supportsCodexToml = supportsCodexToml
        self.mobileAutoSyncNote = mobileAutoSyncNote
    }
}

/// Supported external MCP clients that can connect directly to Project Prism's `prism-mcp-server`
/// or standalone `prism-mcp-stdio` relay executable.
public enum McpClientKind: String, CaseIterable, Identifiable, Sendable {
    case antigravity = "antigravity"
    case cursor = "cursor"
    case claudeDesktop = "claude_desktop"
    case geminiCli = "gemini_cli"
    case chatGPT = "chatgpt"
    case geminiApp = "gemini_app"
    case museCode = "muse_code"

    public var id: String { rawValue }

    public var platformFamily: McpPlatformFamily {
        switch self {
        case .antigravity:
            return .antigravity
        case .cursor:
            return .cursor
        case .claudeDesktop:
            return .claude
        case .geminiCli, .geminiApp:
            return .gemini
        case .chatGPT:
            return .chatGPT
        case .museCode:
            return .metaMuse
        }
    }

    public var displayName: String {
        switch self {
        case .antigravity:
            return "Antigravity（IDE / Desktop 2.0 / CLI agy）"
        case .cursor:
            return "Cursor"
        case .claudeDesktop:
            return "Claude（網頁版 / Desktop / Mobile / Code）"
        case .geminiCli:
            return "Gemini CLI"
        case .chatGPT:
            return "ChatGPT（網頁版 / App / Codex）"
        case .geminiApp:
            return "Gemini（網頁版 / App 版）"
        case .museCode:
            return "Meta Muse（網頁版 / App / Muse Code）"
        }
    }

    public var defaultConfigFilePath: String {
        switch self {
        case .antigravity:
            return "~/.gemini/config/mcp_config.json"
        case .cursor:
            return "~/.cursor/mcp.json"
        case .claudeDesktop:
            return "~/Library/Application Support/Claude/claude_desktop_config.json"
        case .geminiCli:
            return "~/.gemini/settings.json"
        case .chatGPT:
            return "ChatGPT 設定 → Apps / Connectors（Codex: ~/.codex/config.toml）"
        case .geminiApp:
            return "Settings → Connected Apps → Custom apps → Add a custom app"
        case .museCode:
            return "~/.muse/settings.json"
        }
    }

    /// Additional supported configuration file paths for multi-scope clients.
    public var secondaryConfigFilePaths: [String] {
        switch self {
        case .antigravity:
            return [".agents/mcp_config.json"]
        case .chatGPT:
            return ["~/.codex/config.toml"]
        case .claudeDesktop:
            return ["Settings → Connectors → Add custom connector"]
        case .museCode:
            return ["Settings → Connectors"]
        default:
            return []
        }
    }

    /// Structured cross-platform guidance for the 5 major AI ecosystems + Cursor.
    public var platformGuidance: McpPlatformGuidance {
        switch self {
        case .chatGPT:
            return McpPlatformGuidance(
                family: .chatGPT,
                supportedSurfaces: ["ChatGPT 網頁版", "ChatGPT App 版", "ChatGPT Codex 桌面／CLI"],
                remoteRegistrationPath: "Settings → Apps / Connectors → Add custom MCP server（支援 Remote HTTPS /mcp + OAuth 2.1 與 OpenAI Secure MCP Tunnel tunnel_id）",
                localConfigPaths: ["~/.codex/config.toml"],
                supportsRemoteHttpsOAuth: true,
                supportsOpenAiSecureTunnel: true,
                supportsLocalStdio: true,
                supportsCodexToml: true,
                mobileAutoSyncNote: "於 ChatGPT 網頁版完成 Remote MCP 或 OpenAI Secure MCP Tunnel 綁定後，同帳號之 ChatGPT App 會自動同步可用連線。"
            )
        case .geminiApp:
            return McpPlatformGuidance(
                family: .gemini,
                supportedSurfaces: ["Gemini 網頁版", "Gemini 行動 App（iOS / Android）"],
                remoteRegistrationPath: "Settings → Connected Apps → Custom apps → Add a custom app",
                localConfigPaths: [],
                supportsRemoteHttpsOAuth: true,
                supportsOpenAiSecureTunnel: false,
                supportsLocalStdio: false,
                supportsCodexToml: false,
                mobileAutoSyncNote: "於 Gemini 網頁版完成 HTTPS /mcp（OAuth 2.1 + DCR）自訂應用程式註冊後，行動版 Gemini App 將自動同步。"
            )
        case .geminiCli:
            return McpPlatformGuidance(
                family: .gemini,
                supportedSurfaces: ["Gemini CLI"],
                remoteRegistrationPath: "Settings → Connected Apps → Custom apps → Add a custom app",
                localConfigPaths: ["~/.gemini/settings.json"],
                supportsRemoteHttpsOAuth: true,
                supportsOpenAiSecureTunnel: false,
                supportsLocalStdio: true,
                supportsCodexToml: false,
                mobileAutoSyncNote: nil
            )
        case .claudeDesktop:
            return McpPlatformGuidance(
                family: .claude,
                supportedSurfaces: ["Claude 網頁版", "Claude Desktop", "Claude Mobile", "Claude Code"],
                remoteRegistrationPath: "Settings → Connectors → Add custom connector",
                localConfigPaths: ["~/Library/Application Support/Claude/claude_desktop_config.json"],
                supportsRemoteHttpsOAuth: true,
                supportsOpenAiSecureTunnel: false,
                supportsLocalStdio: true,
                supportsCodexToml: false,
                mobileAutoSyncNote: "於 Claude 網頁版 Settings → Connectors 新增 Remote HTTPS + OAuth 2.1 Connector 後，Claude Desktop 與 Mobile 會同步生效；本機免隧道則使用 claude_desktop_config.json stdio。"
            )
        case .museCode:
            return McpPlatformGuidance(
                family: .metaMuse,
                supportedSurfaces: ["Meta Muse 網頁版", "Meta Muse App", "Muse Code"],
                remoteRegistrationPath: "Settings → Connectors",
                localConfigPaths: ["~/.muse/settings.json"],
                supportsRemoteHttpsOAuth: true,
                supportsOpenAiSecureTunnel: false,
                supportsLocalStdio: true,
                supportsCodexToml: false,
                mobileAutoSyncNote: "Meta Muse 網頁版與 App 透過 Settings → Connectors 連接 Remote Streamable HTTP + OAuth 2.1；Muse Code 本機直連寫入 ~/.muse/settings.json。"
            )
        case .antigravity:
            return McpPlatformGuidance(
                family: .antigravity,
                supportedSurfaces: ["Antigravity IDE", "Antigravity Desktop 2.0", "Antigravity CLI (agy)"],
                remoteRegistrationPath: "~/.gemini/config/mcp_config.json 或 .agents/mcp_config.json（serverUrl）",
                localConfigPaths: ["~/.gemini/config/mcp_config.json", ".agents/mcp_config.json"],
                supportsRemoteHttpsOAuth: true,
                supportsOpenAiSecureTunnel: false,
                supportsLocalStdio: true,
                supportsCodexToml: false,
                mobileAutoSyncNote: nil
            )
        case .cursor:
            return McpPlatformGuidance(
                family: .cursor,
                supportedSurfaces: ["Cursor IDE"],
                remoteRegistrationPath: "~/.cursor/mcp.json",
                localConfigPaths: ["~/.cursor/mcp.json"],
                supportsRemoteHttpsOAuth: true,
                supportsOpenAiSecureTunnel: false,
                supportsLocalStdio: true,
                supportsCodexToml: false,
                mobileAutoSyncNote: nil
            )
        }
    }

    /// Whether Project Prism can safely merge this client's JSON config directly on disk.
    public var supportsDirectLocalJsonInstall: Bool {
        switch self {
        case .antigravity, .cursor, .claudeDesktop, .geminiCli, .museCode:
            return true
        case .chatGPT, .geminiApp:
            return false
        }
    }

    public var rootServersKey: String {
        switch self {
        case .museCode:
            return "mcp_servers"
        default:
            return "mcpServers"
        }
    }

    public var expandedConfigFileURL: URL {
        let expanded = NSString(string: defaultConfigFilePath).expandingTildeInPath
        return URL(fileURLWithPath: expanded)
    }
}

/// Transport mode offered in generated MCP client configuration snippets.
public enum McpTransportMode: String, CaseIterable, Identifiable, Sendable {
    case stdio = "stdio"
    case streamableHttp = "streamable_http"
    case remoteHttpsOAuth = "remote_https_oauth"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .stdio:
            return "stdio（零設定直連）"
        case .streamableHttp:
            return "127.0.0.1 Streamable HTTP"
        case .remoteHttpsOAuth:
            return "Remote HTTPS + OAuth 2.1（雲端 AI 用戶端）"
        }
    }
}

/// Inputs required to generate deterministic, zero-plaintext-token MCP client configs.
public struct McpClientConfigOptions: Sendable, Equatable {
    public static let defaultServerName = "project-prism"
    public static let defaultBundledBinaryPath = "/Applications/Prism.app/Contents/MacOS/prism-mcp-server"
    public static let defaultStdioBinaryPath = "/Applications/Prism.app/Contents/MacOS/prism-mcp-stdio"
    public static let defaultCodexConfigPath = "~/.codex/config.toml"
    public static let defaultHttpEndpoint = "http://127.0.0.1:49200/mcp"
    public static let tokenEnvironmentVariablePlaceholder = "${PRISM_MCP_TOKEN}"

    public let serverName: String
    public let executablePath: String
    public let stdioExecutablePath: String?
    public let useStandaloneStdioBinary: Bool
    public let dataDir: String?
    public let zeroAiConfigPath: String?
    public let httpEndpointURL: String
    public let remoteHttpsEndpointURL: String?
    public let openaiTunnelID: String?
    public let tokenFilePath: String?
    public let enableExtensions: Bool
    public let customToolsFilePath: String?

    public init(
        serverName: String = McpClientConfigOptions.defaultServerName,
        executablePath: String = McpClientConfigOptions.defaultBundledBinaryPath,
        stdioExecutablePath: String? = nil,
        useStandaloneStdioBinary: Bool = false,
        dataDir: String? = nil,
        zeroAiConfigPath: String? = nil,
        httpEndpointURL: String = McpClientConfigOptions.defaultHttpEndpoint,
        remoteHttpsEndpointURL: String? = nil,
        openaiTunnelID: String? = nil,
        tokenFilePath: String? = nil,
        enableExtensions: Bool = true,
        customToolsFilePath: String? = nil
    ) {
        self.serverName = serverName
        self.executablePath = executablePath
        self.stdioExecutablePath = stdioExecutablePath
        self.useStandaloneStdioBinary = useStandaloneStdioBinary
        self.dataDir = dataDir
        self.zeroAiConfigPath = zeroAiConfigPath
        self.httpEndpointURL = httpEndpointURL
        self.remoteHttpsEndpointURL = remoteHttpsEndpointURL
        self.openaiTunnelID = openaiTunnelID
        self.tokenFilePath = tokenFilePath
        self.enableExtensions = enableExtensions
        self.customToolsFilePath = customToolsFilePath
    }
}

/// Result returned by `McpClientConfigGenerator.generateCodexToml`, ready for `~/.codex/config.toml`.
public struct GeneratedCodexTomlConfig: Sendable, Equatable {
    public let targetConfigPath: String
    public let serverName: String
    public let tomlSnippet: String
    public let setupInstruction: String
    public let securityNotice: String

    public init(
        targetConfigPath: String,
        serverName: String,
        tomlSnippet: String,
        setupInstruction: String,
        securityNotice: String
    ) {
        self.targetConfigPath = targetConfigPath
        self.serverName = serverName
        self.tomlSnippet = tomlSnippet
        self.setupInstruction = setupInstruction
        self.securityNotice = securityNotice
    }
}

/// Result returned by `McpClientConfigGenerator`, bundling valid JSON (plus optional Codex TOML / workspace snippets)
/// with non-secret setup instructions.
public struct GeneratedMcpClientConfig: Sendable, Equatable {
    public let client: McpClientKind
    public let transport: McpTransportMode
    public let format: McpConfigFormat
    public let targetConfigPath: String
    public let secondaryConfigPaths: [String]
    public let jsonSnippet: String
    public let codexTomlSnippet: String?
    public let tokenSetupInstruction: String?
    public let platformGuidance: McpPlatformGuidance
    public let securityNotice: String

    public init(
        client: McpClientKind,
        transport: McpTransportMode,
        format: McpConfigFormat = .json,
        targetConfigPath: String,
        secondaryConfigPaths: [String] = [],
        jsonSnippet: String,
        codexTomlSnippet: String? = nil,
        tokenSetupInstruction: String?,
        platformGuidance: McpPlatformGuidance? = nil,
        securityNotice: String
    ) {
        self.client = client
        self.transport = transport
        self.format = format
        self.targetConfigPath = targetConfigPath
        self.secondaryConfigPaths = secondaryConfigPaths
        self.jsonSnippet = jsonSnippet
        self.codexTomlSnippet = codexTomlSnippet
        self.tokenSetupInstruction = tokenSetupInstruction
        self.platformGuidance = platformGuidance ?? client.platformGuidance
        self.securityNotice = securityNotice
    }
}

public enum McpClientConfigGeneratorError: Error, LocalizedError, Sendable, Equatable {
    case emptyExecutablePath
    case insecureHttpEndpoint(String)
    case insecureRemoteHttpsEndpoint(String)
    case invalidOpenAiTunnelID(String)
    case jsonEncodingFailed

    public var errorDescription: String? {
        switch self {
        case .emptyExecutablePath:
            return "prism-mcp-server / prism-mcp-stdio 執行檔路徑不可為空。"
        case .insecureHttpEndpoint(let endpoint):
            return "Streamable HTTP 端點僅允許 127.0.0.1 或 localhost（拒絕：\(endpoint)）。"
        case .insecureRemoteHttpsEndpoint(let endpoint):
            return "Remote MCP 端點必須為有效的外部 HTTPS 網址且不可含內嵌帳密（拒絕：\(endpoint)）。"
        case .invalidOpenAiTunnelID(let tunnelID):
            return "OpenAI Secure MCP Tunnel ID 格式不合法（僅允許英數字與 -/_，拒絕：\(tunnelID)）。"
        case .jsonEncodingFailed:
            return "無法編碼 MCP Client JSON 設定檔。"
        }
    }
}

/// Generates valid, copy-ready JSON & Codex TOML configuration snippets for all 5 major AI platforms
/// (ChatGPT / Codex, Gemini Web/App/CLI, Claude Web/Desktop/Mobile/Code, Meta Muse / Muse Code,
/// Antigravity IDE/Desktop 2.0/CLI) as well as Cursor.
///
/// Hard security invariant:
/// Generated configs NEVER embed any plaintext Bearer Token. Streamable HTTP configs ALWAYS use
/// the `${PRISM_MCP_TOKEN}` placeholder, Remote configs use OAuth 2.1 (PKCE S256 + DCR), and
/// `prism-mcp-stdio` / Codex TOML configs emit zero secrets.
public enum McpClientConfigGenerator {
    public static let securityGuardNotice =
        "所有外部 MCP Client 呼叫皆強制受本機 Zero-AI 敏感網域封鎖、Taint Tracking 與不可偽造紅燈 NSPanel 保護，且不暴露任何修改安全策略的 Tool。"

    public static func generate(
        for client: McpClientKind,
        transport: McpTransportMode,
        options: McpClientConfigOptions
    ) throws -> GeneratedMcpClientConfig {
        let serverKey = options.serverName.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveServerName = serverKey.isEmpty ? McpClientConfigOptions.defaultServerName : serverKey

        let serverEntry: [String: Any]
        let tokenInstruction: String?

        switch transport {
        case .stdio:
            let resolvedStdio = try resolveStdioCommandAndArgs(options: options)
            serverEntry = [
                "command": resolvedStdio.command,
                "args": resolvedStdio.args,
            ]
            tokenInstruction = nil

        case .streamableHttp:
            let endpoint = try validateLoopbackHttpEndpoint(options.httpEndpointURL)
            let authHeaderValue = "Bearer \(McpClientConfigOptions.tokenEnvironmentVariablePlaceholder)"
            let headers: [String: String] = [
                "Authorization": authHeaderValue,
            ]

            switch client {
            case .antigravity:
                serverEntry = [
                    "serverUrl": endpoint,
                    "headers": headers,
                ]
            case .cursor, .claudeDesktop, .chatGPT, .geminiApp, .museCode:
                serverEntry = [
                    "url": endpoint,
                    "headers": headers,
                ]
            case .geminiCli:
                serverEntry = [
                    "httpUrl": endpoint,
                    "headers": headers,
                ]
            }

            let resolvedTokenPath = options.tokenFilePath?.trimmingCharacters(in: .whitespacesAndNewlines)
            let displayTokenPath = (resolvedTokenPath?.isEmpty == false)
                ? resolvedTokenPath!
                : "~/Library/Application Support/com.projectprism.browser.macos/core/mcp-bearer.token"
            let escapedShellPath = displayTokenPath.replacingOccurrences(of: "'", with: "'\\''")
            tokenInstruction =
                "為防止明文憑證寫入設定檔，啟動客戶端前請從 0600 隔離檔載入環境變數：\nexport PRISM_MCP_TOKEN=\"$(cat '\(escapedShellPath)')\""

        case .remoteHttpsOAuth:
            let endpoint = try validateRemoteHttpsEndpoint(options.remoteHttpsEndpointURL ?? "")
            let validatedTunnelID = try validateOptionalOpenAiTunnelID(options.openaiTunnelID)
            let authMeta: [String: Any] = [
                "type": "oauth2.1",
                "pkce": "S256",
                "dynamicClientRegistration": true,
            ]

            switch client {
            case .antigravity:
                serverEntry = [
                    "serverUrl": endpoint,
                ]
            case .chatGPT:
                var entry: [String: Any] = [
                    "url": endpoint,
                    "transport": "streamable_http",
                    "auth": authMeta,
                ]
                if let tunnelID = validatedTunnelID {
                    entry["tunnel_id"] = tunnelID
                }
                serverEntry = entry
            case .cursor, .claudeDesktop, .geminiApp, .museCode:
                serverEntry = [
                    "url": endpoint,
                    "auth": authMeta,
                ]
            case .geminiCli:
                serverEntry = [
                    "httpUrl": endpoint,
                    "auth": authMeta,
                ]
            }

            tokenInstruction = buildRemoteInstruction(
                for: client,
                endpoint: endpoint,
                openaiTunnelID: validatedTunnelID
            )
        }

        let rootObject: [String: Any] = [
            client.rootServersKey: [
                effectiveServerName: serverEntry,
            ],
        ]

        let jsonData: Data
        do {
            jsonData = try JSONSerialization.data(
                withJSONObject: rootObject,
                options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            )
        } catch {
            throw McpClientConfigGeneratorError.jsonEncodingFailed
        }

        guard let jsonString = String(data: jsonData, encoding: .utf8) else {
            throw McpClientConfigGeneratorError.jsonEncodingFailed
        }

        let codexSnippet: String?
        if client == .chatGPT {
            codexSnippet = try? generateCodexToml(
                options: options,
                preferStandaloneStdio: options.useStandaloneStdioBinary
            ).tomlSnippet
        } else {
            codexSnippet = nil
        }

        return GeneratedMcpClientConfig(
            client: client,
            transport: transport,
            format: .json,
            targetConfigPath: client.defaultConfigFilePath,
            secondaryConfigPaths: client.secondaryConfigFilePaths,
            jsonSnippet: jsonString,
            codexTomlSnippet: codexSnippet,
            tokenSetupInstruction: tokenInstruction,
            platformGuidance: client.platformGuidance,
            securityNotice: securityGuardNotice
        )
    }

    /// Generates a clean, zero-argument `stdio` JSON config pointing to `prism-mcp-stdio`.
    /// Suitable for Claude Desktop, Antigravity (`~/.gemini/config/mcp_config.json` & `.agents/mcp_config.json`),
    /// Meta Muse Code (`~/.muse/settings.json`), Cursor, and Gemini CLI.
    public static func generateCleanStdio(
        for client: McpClientKind,
        serverName: String = McpClientConfigOptions.defaultServerName,
        stdioBinaryPath: String = McpClientConfigOptions.defaultStdioBinaryPath
    ) throws -> GeneratedMcpClientConfig {
        let options = McpClientConfigOptions(
            serverName: serverName,
            executablePath: stdioBinaryPath,
            stdioExecutablePath: stdioBinaryPath,
            useStandaloneStdioBinary: true
        )
        return try generate(for: client, transport: .stdio, options: options)
    }

    /// Generates a strictly valid TOML configuration snippet for ChatGPT Codex Desktop / CLI (`~/.codex/config.toml`).
    ///
    /// Security invariant: NEVER includes plaintext Bearer Tokens or environment secret literals.
    public static func generateCodexToml(
        options: McpClientConfigOptions = McpClientConfigOptions(useStandaloneStdioBinary: true),
        preferStandaloneStdio: Bool = true
    ) throws -> GeneratedCodexTomlConfig {
        let serverKey = options.serverName.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveServerName = serverKey.isEmpty ? McpClientConfigOptions.defaultServerName : serverKey

        let effectiveOptions: McpClientConfigOptions
        if preferStandaloneStdio && !options.useStandaloneStdioBinary {
            effectiveOptions = McpClientConfigOptions(
                serverName: effectiveServerName,
                executablePath: options.executablePath,
                stdioExecutablePath: options.stdioExecutablePath ?? McpClientConfigOptions.defaultStdioBinaryPath,
                useStandaloneStdioBinary: true,
                dataDir: options.dataDir,
                zeroAiConfigPath: options.zeroAiConfigPath,
                httpEndpointURL: options.httpEndpointURL,
                remoteHttpsEndpointURL: options.remoteHttpsEndpointURL,
                openaiTunnelID: options.openaiTunnelID,
                tokenFilePath: options.tokenFilePath,
                enableExtensions: options.enableExtensions,
                customToolsFilePath: options.customToolsFilePath
            )
        } else {
            effectiveOptions = options
        }

        let resolved = try resolveStdioCommandAndArgs(options: effectiveOptions)
        let tomlKey = formatTomlTableKeySegment(effectiveServerName)
        let escapedCommand = escapeTomlBasicString(resolved.command)
        let formattedArgs = resolved.args
            .map { "\"\(escapeTomlBasicString($0))\"" }
            .joined(separator: ", ")

        let tomlSnippet = """
        [mcp_servers.\(tomlKey)]
        command = "\(escapedCommand)"
        args = [\(formattedArgs)]
        """

        let instruction =
            "將以上 TOML 片段貼入 \(McpClientConfigOptions.defaultCodexConfigPath) 即可連線 ChatGPT Codex 桌面版／CLI（零明文 Token；由本機 \(URL(fileURLWithPath: resolved.command).lastPathComponent) 安全對接 127.0.0.1）。"

        return GeneratedCodexTomlConfig(
            targetConfigPath: McpClientConfigOptions.defaultCodexConfigPath,
            serverName: effectiveServerName,
            tomlSnippet: tomlSnippet,
            setupInstruction: instruction,
            securityNotice: securityGuardNotice
        )
    }

    /// Validates that a Streamable HTTP endpoint points strictly to `http://127.0.0.1:<port>/...`
    /// or `http://localhost:<port>/...` without embedded credentials.
    public static func validateLoopbackHttpEndpoint(_ rawEndpoint: String) throws -> String {
        let trimmed = rawEndpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              scheme == "http",
              let host = components.host?.lowercased(),
              (host == "127.0.0.1" || host == "localhost"),
              components.user == nil,
              components.password == nil,
              let canonical = components.url?.absoluteString
        else {
            throw McpClientConfigGeneratorError.insecureHttpEndpoint(trimmed)
        }
        return canonical
    }

    /// Validates that a Remote MCP endpoint uses strict HTTPS with a non-loopback FQDN and no embedded credentials.
    public static func validateRemoteHttpsEndpoint(_ rawEndpoint: String) throws -> String {
        let trimmed = rawEndpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              scheme == "https",
              let host = components.host?.lowercased(),
              !host.isEmpty,
              host.contains("."),
              host != "127.0.0.1",
              host != "localhost",
              host != "::1",
              components.user == nil,
              components.password == nil,
              let canonical = components.url?.absoluteString
        else {
            throw McpClientConfigGeneratorError.insecureRemoteHttpsEndpoint(trimmed)
        }
        return canonical
    }

    // MARK: - Private Helpers

    private static func resolveStdioCommandAndArgs(
        options: McpClientConfigOptions
    ) throws -> (command: String, args: [String]) {
        if options.useStandaloneStdioBinary {
            let candidate = (options.stdioExecutablePath ?? McpClientConfigOptions.defaultStdioBinaryPath)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !candidate.isEmpty else {
                throw McpClientConfigGeneratorError.emptyExecutablePath
            }
            // Standalone `prism-mcp-stdio` auto-discovers the live loopback Prism MCP server
            // with zero CLI arguments and zero secrets in client config files.
            return (candidate, [])
        }

        let binaryPath = options.executablePath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !binaryPath.isEmpty else {
            throw McpClientConfigGeneratorError.emptyExecutablePath
        }

        var args: [String] = ["--transport", "stdio"]
        if options.enableExtensions {
            args.append("--enable-extensions")
        }
        if let dataDir = options.dataDir?.trimmingCharacters(in: .whitespacesAndNewlines),
           !dataDir.isEmpty
        {
            args.append(contentsOf: ["--data-dir", dataDir])
        }
        if let zeroAiPath = options.zeroAiConfigPath?.trimmingCharacters(in: .whitespacesAndNewlines),
           !zeroAiPath.isEmpty
        {
            args.append(contentsOf: ["--zero-ai-config", zeroAiPath])
        }
        if let customTools = options.customToolsFilePath?.trimmingCharacters(in: .whitespacesAndNewlines),
           !customTools.isEmpty
        {
            args.append(contentsOf: ["--custom-tools-file", customTools])
        }
        return (binaryPath, args)
    }

    private static func validateOptionalOpenAiTunnelID(_ raw: String?) throws -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard RemoteMcpTunnelController.isValidTunnelID(trimmed) else {
            throw McpClientConfigGeneratorError.invalidOpenAiTunnelID(trimmed)
        }
        return trimmed
    }

    private static func buildRemoteInstruction(
        for client: McpClientKind,
        endpoint: String,
        openaiTunnelID: String?
    ) -> String {
        switch client {
        case .chatGPT:
            let tunnelDetail: String
            if let tunnelID = openaiTunnelID {
                tunnelDetail = "（OpenAI Secure MCP Tunnel tunnel_id：\(tunnelID)）"
            } else {
                tunnelDetail = "（亦支援 OpenAI Secure MCP Tunnel，啟用後填入 tunnel_id 即可直連）"
            }
            return "ChatGPT 網頁版 / App 版：開啟 Settings → Apps / Connectors → Add custom MCP server，貼上 Remote Streamable HTTP 端點 \(endpoint) 並選擇 OAuth 2.1 授權\(tunnelDetail)。Codex 桌面版／CLI 請直接貼入下方 ~/.codex/config.toml 片段。"

        case .geminiApp:
            return "Gemini 網頁版 / App 版：前往 Settings → Connected Apps → Custom apps → Add a custom app，填入 HTTPS /mcp 端點 \(endpoint) 完成 OAuth 2.1 + DCR 授權；於網頁版註冊完成後，行動版 Gemini App 將自動同步。"

        case .claudeDesktop:
            return "Claude 網頁版 / Desktop / Mobile / Code：前往 Settings → Connectors → Add custom connector，貼上 Remote HTTPS 端點 \(endpoint) 完成 OAuth 2.1 授權（Desktop / Mobile 自動同步）；本機免隧道模式請改用 claude_desktop_config.json 的 stdio 設定。"

        case .museCode:
            return "Meta Muse（網頁版 / App / Muse Code）：網頁版與 App 前往 Settings → Connectors 填入 Remote Streamable HTTP 端點 \(endpoint) 完成 OAuth 2.1 授權；Muse Code 本機直連則將設定寫入 ~/.muse/settings.json。"

        case .antigravity:
            return "Antigravity（IDE / Desktop 2.0 / CLI agy）：寫入 ~/.gemini/config/mcp_config.json（全域）或 .agents/mcp_config.json（工作區），同時支援本機 stdio 與遠端 serverUrl（\(endpoint)）自動 OAuth 2.1（PKCE + DCR）。"

        case .geminiCli:
            return "Gemini CLI：寫入 ~/.gemini/settings.json（遠端採用 OAuth 2.1 PKCE S256 + DCR，無需靜態 Bearer Token）；行動端請於 Gemini 網頁版 Settings → Connected Apps → Custom apps 註冊同步。"

        case .cursor:
            return "遠端模式採用 OAuth 2.1（PKCE S256 + RFC 7591 DCR），不需靜態 Bearer Token；連線時請在 macOS 原生授權面板點選核准。"
        }
    }

    /// Formats a TOML key segment using a bare key when safe (`[A-Za-z0-9_-]+`) or a properly escaped basic string otherwise.
    private static func formatTomlTableKeySegment(_ rawKey: String) -> String {
        let isBareKey = !rawKey.isEmpty && rawKey.unicodeScalars.allSatisfy { scalar in
            (scalar >= "A" && scalar <= "Z")
                || (scalar >= "a" && scalar <= "z")
                || (scalar >= "0" && scalar <= "9")
                || scalar == "_"
                || scalar == "-"
        }
        if isBareKey {
            return rawKey
        }
        return "\"\(escapeTomlBasicString(rawKey))\""
    }

    /// Escapes a string according to TOML 1.0 basic string rules to prevent structural or control-character injection.
    private static func escapeTomlBasicString(_ raw: String) -> String {
        var result = ""
        result.reserveCapacity(raw.count)
        for scalar in raw.unicodeScalars {
            switch scalar {
            case "\\":
                result.append("\\\\")
            case "\"":
                result.append("\\\"")
            case "\u{0008}":
                result.append("\\b")
            case "\t":
                result.append("\\t")
            case "\n":
                result.append("\\n")
            case "\u{000C}":
                result.append("\\f")
            case "\r":
                result.append("\\r")
            default:
                if scalar.value < 0x20 || scalar.value == 0x7F {
                    result.append(String(format: "\\u%04X", scalar.value))
                } else {
                    result.unicodeScalars.append(scalar)
                }
            }
        }
        return result
    }
}
