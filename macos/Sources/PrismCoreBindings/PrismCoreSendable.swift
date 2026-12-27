// Swift 6 Strict Concurrency Sendable conformances for UniFFI-generated value types
// and thread-safe Rust Arc-backed `PrismEngine`.
// Uses `@unchecked Sendable` because extensions reside in a separate file from generated
// `prism_core.swift`, allowing `./macos/scripts/build-xcframework.sh` to regenerate
// `prism_core.swift` cleanly without warnings or manual patches.

extension PrismError: @unchecked Sendable {}
extension TargetKind: @unchecked Sendable {}
extension ReadMode: @unchecked Sendable {}
extension ActionKind: @unchecked Sendable {}
extension RiskTier: @unchecked Sendable {}
extension ShieldMode: @unchecked Sendable {}
extension SidePanelCommand: @unchecked Sendable {}
extension RedActionPolicy: @unchecked Sendable {}

extension BrowserTarget: @unchecked Sendable {}
extension ReadPageRequest: @unchecked Sendable {}
extension ReadPageResponse: @unchecked Sendable {}
extension ActionRequest: @unchecked Sendable {}
extension ActionResult: @unchecked Sendable {}
extension RedActionPrompt: @unchecked Sendable {}
extension ShieldDecision: @unchecked Sendable {}
extension SidePanelResult: @unchecked Sendable {}
extension SecurityPolicyConfig: @unchecked Sendable {}

// Rust `PrismEngine` is backed by thread-safe `Arc<PrismEngine>` with internal synchronization.
extension PrismEngine: @unchecked Sendable {}
