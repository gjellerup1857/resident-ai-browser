import Foundation
import os
import PrismCoreBindings

/// Handler invoked synchronously when Rust `PrismEngine` requires unforgeable native macOS
/// human confirmation for a Red-tier browser action.
public typealias PrismRedActionPromptHandler = @Sendable (RedActionPrompt) -> Bool

/// Thread-safe UniFFI callback bridge that defaults to **fail-closed (`false`)** whenever
/// no human confirmation handler is installed.
final class NativeSecurityUiBridge: NativeSecurityUiCallback, @unchecked Sendable {
    private let handlerLock: OSAllocatedUnfairLock<PrismRedActionPromptHandler?>

    init(handler: PrismRedActionPromptHandler? = nil) {
        self.handlerLock = OSAllocatedUnfairLock(initialState: handler)
    }

    func setHandler(_ handler: PrismRedActionPromptHandler?) {
        handlerLock.withLock { current in
            current = handler
        }
    }

    func requestRedActionApproval(prompt: RedActionPrompt) -> Bool {
        // Copy closure and release lock before invoking potentially blocking native NSPanel UI.
        let activeHandler = handlerLock.withLock { $0 }
        guard let activeHandler else {
            // Non-negotiable fail-closed default: never auto-approve without an active human prompt.
            return false
        }
        return activeHandler(prompt)
    }
}
