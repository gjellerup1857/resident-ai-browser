import AppKit
import PrismCoreBindings

// ============================================================================
// Sprint 3 Clean Extension Points (Intentional Sprint 2 Boundaries)
// ============================================================================
// Sprint 2 intentionally does NOT implement the Sprint 3 44px Side Panel Rail
// or the interactive Red-Tier NSPanel confirmation workflow. These lightweight
// protocols reserve clean injection hooks on BrowserWindowController so Sprint 3
// can plug them in with zero architectural refactoring.

/// Extension hook reserved for Sprint 3's toggleable 44px Native Side Panel Rail.
@MainActor
public protocol SidePanelSlotProviding: AnyObject {
    var containerView: NSView { get }
    var isVisible: Bool { get }
    func setVisible(_ visible: Bool, animated: Bool)
}

/// Extension hook reserved for Sprint 3's unforgeable AppKit Red-Tier confirmation NSPanel.
public protocol RedActionConfirmationPresenting: Sendable {
    func presentConfirmation(for prompt: RedActionPrompt) -> Bool
}
