import Foundation
import LocalAuthentication
import os

/// Errors raised when enforcing the macOS human-presence security gate.
public enum SecurityGateError: Error, Sendable, Equatable, LocalizedError {
    /// Human authentication via Touch ID or macOS system password was not granted.
    case authenticationRequired
    /// Requested security policy violates hard bounds (e.g., `maxAgentSteps` outside `1...100`).
    case invalidPolicy(String)

    public var errorDescription: String? {
        switch self {
        case .authenticationRequired:
            return "macOS Touch ID or system password authentication is required to change security policies."
        case .invalidPolicy(let details):
            return "Invalid security policy configuration: \(details)"
        }
    }
}

/// Outcome returned by a `HumanAuthPolicyEvaluator`.
public enum LocalAuthOutcome: Sendable, Equatable {
    case authenticated
    case denied(reason: String)
    case unavailable(reason: String)

    public var isAuthenticated: Bool {
        if case .authenticated = self {
            return true
        }
        return false
    }
}

/// Protocol abstracting macOS `LocalAuthentication` owner verification for testability.
public protocol HumanAuthPolicyEvaluator: Sendable {
    func canEvaluateOwnerAuthentication() -> Bool
    func evaluateOwnerAuthentication(localizedReason: String) async -> LocalAuthOutcome
}

/// Production macOS `LocalAuthentication` evaluator using `.deviceOwnerAuthentication`
/// (supports Touch ID with automatic fallback to macOS system password).
public final class SystemLocalAuthEvaluator: HumanAuthPolicyEvaluator, Sendable {
    public init() {}

    public func canEvaluateOwnerAuthentication() -> Bool {
        let context = makeFreshContext()
        var error: NSError?
        return context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error)
    }

    public func evaluateOwnerAuthentication(localizedReason: String) async -> LocalAuthOutcome {
        let trimmedReason = localizedReason.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedReason.isEmpty else {
            return .denied(reason: "Authentication reason must not be empty.")
        }

        let context = makeFreshContext()
        var canEvalError: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &canEvalError) else {
            let message = canEvalError?.localizedDescription ?? "Device owner authentication is unavailable."
            return .unavailable(reason: message)
        }

        do {
            let authenticated = try await context.evaluatePolicy(
                .deviceOwnerAuthentication,
                localizedReason: trimmedReason
            )
            return authenticated
                ? .authenticated
                : .denied(reason: "Device owner authentication did not succeed.")
        } catch let laError as LAError {
            switch laError.code {
            case .biometryNotAvailable, .biometryNotEnrolled, .passcodeNotSet:
                return .unavailable(reason: laError.localizedDescription)
            default:
                return .denied(reason: laError.localizedDescription)
            }
        } catch {
            return .denied(reason: error.localizedDescription)
        }
    }

    private func makeFreshContext() -> LAContext {
        let context = LAContext()
        // Never silently reuse a previous Touch ID unlock when mutating security policies.
        context.touchIDAuthenticationAllowableReuseDuration = 0
        return context
    }
}

/// High-friction human verification gate required before relaxing any Prism security guard.
public final class LocalAuthGate: Sendable {
    public let evaluator: any HumanAuthPolicyEvaluator

    public init(evaluator: any HumanAuthPolicyEvaluator = SystemLocalAuthEvaluator()) {
        self.evaluator = evaluator
    }

    /// Production gate backed by macOS `LAContext(.deviceOwnerAuthentication)`.
    public static var live: LocalAuthGate {
        LocalAuthGate(evaluator: SystemLocalAuthEvaluator())
    }

    public func canEvaluateAuthentication() -> Bool {
        evaluator.canEvaluateOwnerAuthentication()
    }

    public func evaluate(reason: String) async -> LocalAuthOutcome {
        let trimmed = reason.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return .denied(reason: "Authentication reason must not be empty.")
        }
        return await evaluator.evaluateOwnerAuthentication(localizedReason: trimmed)
    }

    /// Requires human authentication; throws `SecurityGateError.authenticationRequired` on any
    /// non-authenticated outcome (denied, cancelled, unavailable, or empty reason).
    public func requireHumanAuthentication(reason: String) async throws {
        let outcome = await evaluate(reason: reason)
        guard outcome.isAuthenticated else {
            throw SecurityGateError.authenticationRequired
        }
    }
}

/// Deterministic test evaluator for verifying both authentication-denied and
/// authentication-approved paths in automated tests without triggering system Touch ID UI.
public final class StubHumanAuthEvaluator: HumanAuthPolicyEvaluator, Sendable {
    private struct State: Sendable {
        var canEvaluate: Bool
        var outcome: LocalAuthOutcome
        var evaluationCount: Int = 0
        var recordedReasons: [String] = []
    }

    private let state: OSAllocatedUnfairLock<State>

    public init(canEvaluate: Bool = true, outcome: LocalAuthOutcome) {
        self.state = OSAllocatedUnfairLock(
            initialState: State(canEvaluate: canEvaluate, outcome: outcome)
        )
    }

    public func setOutcome(_ outcome: LocalAuthOutcome) {
        state.withLock { $0.outcome = outcome }
    }

    public var evaluationCount: Int {
        state.withLock { $0.evaluationCount }
    }

    public var recordedReasons: [String] {
        state.withLock { $0.recordedReasons }
    }

    public func canEvaluateOwnerAuthentication() -> Bool {
        state.withLock { $0.canEvaluate }
    }

    public func evaluateOwnerAuthentication(localizedReason: String) async -> LocalAuthOutcome {
        state.withLock { current in
            current.evaluationCount += 1
            current.recordedReasons.append(localizedReason)
            return current.outcome
        }
    }
}
