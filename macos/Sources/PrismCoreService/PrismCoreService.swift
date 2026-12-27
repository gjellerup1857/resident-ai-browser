import Foundation
@_exported import PrismCoreBindings
@_exported import PrismSecurity

/// Thread-safe Swift 6 facade wrapping the real Rust `PrismEngine` exposed via UniFFI.
///
/// Enforces the non-negotiable Human UI-Only security invariant:
/// - The underlying `PrismEngine` is kept private so no external caller can invoke
///   `updateSecurityPolicy` without passing through `updateSecurityPolicyWithHumanAuth`.
/// - `NativeSecurityUiCallback` defaults to fail-closed (`false`).
/// - `evaluateNetworkRequest` calls directly into Rust `prism-shields` (`adblock-rust`)
///   synchronously with zero Swift-side lock contention (`< 0.1ms`).
public final class PrismCoreService: Sendable {
    private let engine: PrismEngine
    private let uiBridge: NativeSecurityUiBridge

    /// Directory used by Rust `PrismEngine` for SQLite persistence and append-only audit logs.
    public let dataDirectoryPath: String
    /// Resolved path to `zero_ai_domains.toml` (empty string triggers Rust's embedded fail-closed fallback).
    public let zeroAiConfigPath: String

    /// Initializes the real Rust `PrismEngine` with isolated storage and fail-closed Red-action bridge.
    ///
    /// - Parameters:
    ///   - dataDir: Custom data directory (or `":memory:"`). Defaults to
    ///     `~/Library/Application Support/com.projectprism.browser.macos/core`.
    ///   - zeroAiConfigPath: Explicit path to `zero_ai_domains.toml`. When `nil`, automatically
    ///     locates bundled or repository `contracts/security/zero_ai_domains.toml` (falling back
    ///     to Rust's embedded contract TOML).
    ///   - redActionPromptHandler: Optional synchronous confirmation handler for Red-tier actions.
    ///     Defaults to `nil` (fail-closed, always returning `false`).
    public init(
        dataDir: String? = nil,
        zeroAiConfigPath: String? = nil,
        redActionPromptHandler: PrismRedActionPromptHandler? = nil
    ) {
        let resolvedDataDir = Self.resolveDataDirectory(dataDir)
        let resolvedZeroAiPath = Self.resolveZeroAiConfigPath(zeroAiConfigPath)
        let bridge = NativeSecurityUiBridge(handler: redActionPromptHandler)

        self.dataDirectoryPath = resolvedDataDir
        self.zeroAiConfigPath = resolvedZeroAiPath
        self.uiBridge = bridge
        self.engine = PrismEngine(
            dataDir: resolvedDataDir,
            zeroAiConfigPath: resolvedZeroAiPath,
            uiCallback: bridge
        )
    }

    /// Replaces or clears the native Red-tier confirmation prompt handler.
    /// Passing `nil` restores strict fail-closed (`false`) behavior.
    public func setRedActionPromptHandler(_ handler: PrismRedActionPromptHandler?) {
        uiBridge.setHandler(handler)
    }

    // MARK: - Prism Shields (Hot Path for CEF OnBeforeResourceLoad)

    /// Synchronously evaluates a network request via Rust `prism-shields` (`adblock-rust`).
    /// Designed for CEF `OnBeforeResourceLoad` with zero Swift-side lock contention.
    public func evaluateNetworkRequest(
        requestUrl: String,
        sourceUrl: String,
        resourceType: String
    ) -> ShieldDecision {
        engine.evaluateNetworkRequest(
            requestUrl: requestUrl,
            sourceUrl: sourceUrl,
            resourceType: resourceType
        )
    }

    /// Persists and applies a per-origin Prism Shields mode (`standard`, `aggressive`, or `paused`).
    public func setShieldMode(origin: String, mode: ShieldMode) {
        engine.setShieldMode(origin: origin, mode: mode)
    }

    /// Returns the active Prism Shields mode for the given origin or URL.
    public func getShieldMode(origin: String) -> ShieldMode {
        engine.getShieldMode(origin: origin)
    }

    // MARK: - Browser Targets, Reading & Guarded Actions

    public func listTargets() throws -> [BrowserTarget] {
        try engine.listTargets()
    }

    public func readPage(_ request: ReadPageRequest) throws -> ReadPageResponse {
        try engine.readPage(req: request)
    }

    public func executeAction(_ request: ActionRequest) throws -> ActionResult {
        try engine.executeAction(req: request)
    }

    public func runDsl(source: String, maxSteps: UInt8) throws -> [ActionResult] {
        try engine.runDsl(dslSource: source, maxSteps: maxSteps)
    }

    public func controlSidepanel(
        command: SidePanelCommand,
        url: String? = nil,
        aiReadEnabled: Bool? = nil
    ) throws -> SidePanelResult {
        try engine.controlSidepanel(
            command: command,
            url: url,
            aiReadEnabled: aiReadEnabled
        )
    }

    /// Emergency 100ms Hardware Takeover (`Esc`): immediately aborts any active agent loop.
    public func cancelActiveAgent() {
        engine.cancelActiveAgent()
    }

    // MARK: - Two-Tier Security Policy & Human-Auth Gate

    /// Returns the active security policy (triggering Rust's auto-revert timer check if elapsed).
    public func getSecurityPolicy() -> SecurityPolicyConfig {
        engine.getSecurityPolicy()
    }

    /// Returns `true` whenever any security guard is relaxed from Safe-by-Default,
    /// driving the persistent `GUARD RELAXED` badge next to the address bar.
    public func isGuardRelaxed() -> Bool {
        getSecurityPolicy().isGuardRelaxed
    }

    /// Mutates the Rust engine's security policy ONLY after verifying human presence via macOS
    /// Touch ID / system password (`LocalAuthentication`).
    ///
    /// - Throws: `SecurityGateError.authenticationRequired` whenever `authGate` does not return
    ///   `.authenticated`, without mutating Rust state.
    /// - Throws: `SecurityGateError.invalidPolicy` if `maxAgentSteps` is outside `1...100`.
    public func updateSecurityPolicyWithHumanAuth(
        config: SecurityPolicyConfig,
        authGate: LocalAuthGate = .live,
        reason: String
    ) async throws {
        // Gate FIRST: never mutate or bypass human authentication under any circumstance.
        try await authGate.requireHumanAuthentication(reason: reason)

        guard
            config.maxAgentSteps >= SecurityPolicyConfig.minAgentSteps
                && config.maxAgentSteps <= SecurityPolicyConfig.maxExpertAgentSteps
        else {
            throw SecurityGateError.invalidPolicy(
                "maxAgentSteps (\(config.maxAgentSteps)) must be between \(SecurityPolicyConfig.minAgentSteps) and \(SecurityPolicyConfig.maxExpertAgentSteps)."
            )
        }

        engine.updateSecurityPolicy(config: config)
    }

    /// Tightens the security policy back to canonical Safe-by-Default settings.
    /// Safe to invoke without Touch ID (e.g., manual restore button or automatic revert).
    public func revertToSafeDefaultSecurityPolicy() {
        engine.updateSecurityPolicy(config: .safeDefault)
    }

    /// Invoked by macOS window lifecycle when a browser window closes.
    /// Automatically reverts a relaxed policy to Safe-by-Default when `autoRevertOnWindowClose` is enabled.
    ///
    /// - Returns: `true` if the guard was relaxed and reverted to Safe-by-Default.
    @discardableResult
    public func handleWindowClosed() -> Bool {
        let current = getSecurityPolicy()
        guard current.isGuardRelaxed && current.autoRevertOnWindowClose else {
            return false
        }
        revertToSafeDefaultSecurityPolicy()
        return true
    }

    // MARK: - Path Resolution Helpers

    public static func defaultDataDirectoryURL() -> URL {
        let appSupport = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first ?? FileManager.default.temporaryDirectory
        return appSupport
            .appendingPathComponent("com.projectprism.browser.macos", isDirectory: true)
            .appendingPathComponent("core", isDirectory: true)
    }

    public static func defaultZeroAiConfigPath() -> String {
        resolveZeroAiConfigPath(nil)
    }

    private static func resolveDataDirectory(_ customDir: String?) -> String {
        if let customDir {
            let trimmed = customDir.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed == ":memory:" || trimmed.isEmpty {
                return trimmed.isEmpty ? ":memory:" : trimmed
            }
            ensureDirectoryExists(atPath: trimmed)
            return trimmed
        }

        let defaultURL = defaultDataDirectoryURL()
        ensureDirectoryExists(atPath: defaultURL.path)
        return defaultURL.path
    }

    private static func ensureDirectoryExists(atPath path: String) {
        let fm = FileManager.default
        if !fm.fileExists(atPath: path) {
            try? fm.createDirectory(
                atPath: path,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: NSNumber(value: Int16(0o700))]
            )
        }
    }

    private static func resolveZeroAiConfigPath(_ explicitPath: String?) -> String {
        let fm = FileManager.default
        if let explicitPath {
            let trimmed = explicitPath.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty && fm.isReadableFile(atPath: trimmed) {
                return trimmed
            }
        }

        if let bundled = Bundle.main.url(forResource: "zero_ai_domains", withExtension: "toml")?.path,
           fm.isReadableFile(atPath: bundled) {
            return bundled
        }

        let searchRoots = [
            URL(fileURLWithPath: fm.currentDirectoryPath),
            URL(fileURLWithPath: #filePath).deletingLastPathComponent(),
        ]

        for root in searchRoots {
            var current = root.standardizedFileURL
            for _ in 0..<8 {
                let candidate = current.appendingPathComponent("contracts/security/zero_ai_domains.toml").path
                if fm.isReadableFile(atPath: candidate) {
                    return candidate
                }
                let parent = current.deletingLastPathComponent()
                if parent.path == current.path {
                    break
                }
                current = parent
            }
        }

        // Empty string instructs Rust `prism-core` to load its embedded contract TOML fail-closed.
        return ""
    }
}
