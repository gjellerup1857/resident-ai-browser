import Foundation
import PrismCoreBindings
import PrismCoreService
import PrismSecurity
import Testing

@Suite("LocalAuthGate & Two-Tier Security Policy Tests")
struct LocalAuthAndPolicyTests {
    private func makeTempDir(_ prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test("LocalAuthGate enforces human approval and rejects denied, unavailable, or empty reasons")
    func localAuthGateBehavior() async throws {
        let deniedEval = StubHumanAuthEvaluator(outcome: .denied(reason: "User cancelled Touch ID"))
        let deniedGate = LocalAuthGate(evaluator: deniedEval)
        #expect(deniedGate.canEvaluateAuthentication() == true)

        await #expect(throws: SecurityGateError.authenticationRequired) {
            try await deniedGate.requireHumanAuthentication(reason: "Relax Zero-AI guard")
        }
        #expect(deniedEval.evaluationCount == 1)
        #expect(deniedEval.recordedReasons == ["Relax Zero-AI guard"])

        // Empty reason must fail closed before calling evaluator.
        let approveEval = StubHumanAuthEvaluator(outcome: .authenticated)
        let approveGate = LocalAuthGate(evaluator: approveEval)
        await #expect(throws: SecurityGateError.authenticationRequired) {
            try await approveGate.requireHumanAuthentication(reason: "   ")
        }
        #expect(approveEval.evaluationCount == 0)

        // Unavailable Touch ID / passcode must throw authenticationRequired.
        let unavailableEval = StubHumanAuthEvaluator(
            canEvaluate: false,
            outcome: .unavailable(reason: "No passcode set")
        )
        let unavailableGate = LocalAuthGate(evaluator: unavailableEval)
        #expect(unavailableGate.canEvaluateAuthentication() == false)
        await #expect(throws: SecurityGateError.authenticationRequired) {
            try await unavailableGate.requireHumanAuthentication(reason: "Enable Expert Mode")
        }

        // Valid reason + authenticated succeeds.
        try await approveGate.requireHumanAuthentication(reason: "Enable Expert Mode")
        #expect(approveEval.evaluationCount == 1)

        // System evaluator capability probe must be safe to query without crashing.
        _ = SystemLocalAuthEvaluator().canEvaluateOwnerAuthentication()
    }

    @Test("updateSecurityPolicyWithHumanAuth refuses mutation when LocalAuthGate denies")
    func deniedAuthNeverMutatesRustPolicy() async throws {
        let tempDir = try makeTempDir("prism-auth-denied")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let service = PrismCoreService(dataDir: tempDir.path)
        let initialPolicy = service.getSecurityPolicy()
        #expect(initialPolicy == .safeDefault)
        #expect(service.isGuardRelaxed() == false)

        let relaxedCandidate = SecurityPolicyConfig(
            zeroAiDomainsEnabled: false,
            userAllowlistDomains: ["chase.com"],
            redActionPolicy: .expertAutoApprove,
            crossPaneTaintTrackingEnabled: false,
            maxAgentSteps: 80,
            autoRevertMinutes: nil,
            autoRevertOnWindowClose: false
        )

        let deniedGate = LocalAuthGate(
            evaluator: StubHumanAuthEvaluator(outcome: .denied(reason: "Touch ID rejected"))
        )

        await #expect(throws: SecurityGateError.authenticationRequired) {
            try await service.updateSecurityPolicyWithHumanAuth(
                config: relaxedCandidate,
                authGate: deniedGate,
                reason: "Unlock Security Expert Mode"
            )
        }

        // Rust engine state must remain untouched at Safe-by-Default.
        #expect(service.getSecurityPolicy() == initialPolicy)
        #expect(service.isGuardRelaxed() == false)
    }

    @Test("updateSecurityPolicyWithHumanAuth applies relaxed policy after approval, triggers GUARD RELAXED, logs audit trail, and auto-reverts on window close")
    func approvedAuthAppliesPolicyAndAutoReverts() async throws {
        let tempDir = try makeTempDir("prism-auth-approved")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let service = PrismCoreService(dataDir: tempDir.path)
        #expect(service.isGuardRelaxed() == false)

        let evaluator = StubHumanAuthEvaluator(outcome: .authenticated)
        let authGate = LocalAuthGate(evaluator: evaluator)

        let relaxedPolicy = SecurityPolicyConfig(
            zeroAiDomainsEnabled: true,
            userAllowlistDomains: ["sandbox.internal.example"],
            redActionPolicy: .criticalOnly,
            crossPaneTaintTrackingEnabled: false,
            maxAgentSteps: 45,
            autoRevertMinutes: 30,
            autoRevertOnWindowClose: true
        )

        try await service.updateSecurityPolicyWithHumanAuth(
            config: relaxedPolicy,
            authGate: authGate,
            reason: "Authorized security testing session"
        )

        #expect(evaluator.evaluationCount == 1)
        let active = service.getSecurityPolicy()
        #expect(active.userAllowlistDomains == ["sandbox.internal.example"])
        #expect(active.redActionPolicy == .criticalOnly)
        #expect(active.crossPaneTaintTrackingEnabled == false)
        #expect(active.maxAgentSteps == 45)
        #expect(active.autoRevertMinutes == 30)
        #expect(active.autoRevertOnWindowClose == true)
        #expect(service.isGuardRelaxed() == true)

        // Verify Rust appended an audit log entry for native UI policy mutation.
        let auditLogURL = tempDir.appendingPathComponent("security_audit.jsonl")
        #expect(FileManager.default.fileExists(atPath: auditLogURL.path))
        let auditContents = try String(contentsOf: auditLogURL, encoding: .utf8)
        #expect(auditContents.contains("guard_relaxed"))

        // Reject out-of-range maxAgentSteps even after authentication.
        let invalidPolicy = SecurityPolicyConfig(
            zeroAiDomainsEnabled: true,
            userAllowlistDomains: [],
            redActionPolicy: .strict,
            crossPaneTaintTrackingEnabled: true,
            maxAgentSteps: 101,
            autoRevertMinutes: 30,
            autoRevertOnWindowClose: true
        )
        await #expect(throws: SecurityGateError.self) {
            try await service.updateSecurityPolicyWithHumanAuth(
                config: invalidPolicy,
                authGate: authGate,
                reason: "Attempt invalid budget"
            )
        }
        #expect(service.getSecurityPolicy().maxAgentSteps == 45)

        // Window close must automatically revert to Safe-by-Default when autoRevertOnWindowClose is true.
        let didRevert = service.handleWindowClosed()
        #expect(didRevert == true)
        #expect(service.isGuardRelaxed() == false)
        #expect(service.getSecurityPolicy() == .safeDefault)
    }

    @Test("Persistent expert session survives window close until explicit safe-default revert")
    func persistentSessionSurvivesWindowClose() async throws {
        let tempDir = try makeTempDir("prism-persistent-policy")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let service = PrismCoreService(dataDir: tempDir.path)
        let authGate = LocalAuthGate(evaluator: StubHumanAuthEvaluator(outcome: .authenticated))

        let persistentPolicy = SecurityPolicyConfig(
            zeroAiDomainsEnabled: false,
            userAllowlistDomains: [],
            redActionPolicy: .strict,
            crossPaneTaintTrackingEnabled: true,
            maxAgentSteps: 15,
            autoRevertMinutes: nil,
            autoRevertOnWindowClose: false
        )

        try await service.updateSecurityPolicyWithHumanAuth(
            config: persistentPolicy,
            authGate: authGate,
            reason: "Persistent QA automation session"
        )
        #expect(service.isGuardRelaxed() == true)
        #expect(service.handleWindowClosed() == false)
        #expect(service.isGuardRelaxed() == true)

        service.revertToSafeDefaultSecurityPolicy()
        #expect(service.isGuardRelaxed() == false)
        #expect(service.getSecurityPolicy() == .safeDefault)
    }

    @Test("Every individual relaxation axis sets SecurityPolicyConfig.isGuardRelaxed to true")
    func eachRelaxationDimensionSetsGuardRelaxed() {
        #expect(SecurityPolicyConfig.safeDefault.isGuardRelaxed == false)

        var zeroAiOff = SecurityPolicyConfig.safeDefault
        zeroAiOff.zeroAiDomainsEnabled = false
        #expect(zeroAiOff.isGuardRelaxed == true)

        var allowlisted = SecurityPolicyConfig.safeDefault
        allowlisted.userAllowlistDomains = ["staging.example.com"]
        #expect(allowlisted.isGuardRelaxed == true)

        var criticalOnly = SecurityPolicyConfig.safeDefault
        criticalOnly.redActionPolicy = .criticalOnly
        #expect(criticalOnly.isGuardRelaxed == true)

        var expertAuto = SecurityPolicyConfig.safeDefault
        expertAuto.redActionPolicy = .expertAutoApprove
        #expect(expertAuto.isGuardRelaxed == true)

        var taintOff = SecurityPolicyConfig.safeDefault
        taintOff.crossPaneTaintTrackingEnabled = false
        #expect(taintOff.isGuardRelaxed == true)

        var higherBudget = SecurityPolicyConfig.safeDefault
        higherBudget.maxAgentSteps = 16
        #expect(higherBudget.isGuardRelaxed == true)
    }
}
