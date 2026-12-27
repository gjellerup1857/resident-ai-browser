import Foundation
import PrismCoreBindings

public extension SecurityPolicyConfig {
    /// Minimum permitted agent step budget.
    static let minAgentSteps: UInt8 = 1
    /// Safe-by-Default agent step budget (`contracts/security/zero_ai_domains.toml`).
    static let defaultMaxAgentSteps: UInt8 = 15
    /// Hard ceiling even in Security Expert Mode (`contracts/security/zero_ai_domains.toml`).
    static let maxExpertAgentSteps: UInt8 = 100
    /// Default auto-revert interval in minutes when any security guard is relaxed.
    static let defaultAutoRevertMinutes: UInt32 = 30

    /// Canonical Safe-by-Default security configuration matching `prism-guard`.
    static let safeDefault = SecurityPolicyConfig(
        zeroAiDomainsEnabled: true,
        userAllowlistDomains: [],
        redActionPolicy: .strict,
        crossPaneTaintTrackingEnabled: true,
        maxAgentSteps: defaultMaxAgentSteps,
        autoRevertMinutes: defaultAutoRevertMinutes,
        autoRevertOnWindowClose: true
    )

    /// Returns `true` whenever this policy deviates from Safe-by-Default in a weaker direction,
    /// matching Rust `prism_guard::SecurityGuard::is_guard_relaxed` 1:1.
    var isGuardRelaxed: Bool {
        !zeroAiDomainsEnabled
            || !userAllowlistDomains.isEmpty
            || redActionPolicy != .strict
            || !crossPaneTaintTrackingEnabled
            || maxAgentSteps > Self.defaultMaxAgentSteps
    }
}
