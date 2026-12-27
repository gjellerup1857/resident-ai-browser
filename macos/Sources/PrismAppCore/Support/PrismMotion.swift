import AppKit
import QuartzCore

/// 120Hz ProMotion-friendly native AppKit animation helpers that respect Reduce Motion.
@MainActor
public enum PrismMotion {
    public static let fastDuration: TimeInterval = 0.14
    public static let standardDuration: TimeInterval = 0.22

    public static func animate(
        duration: TimeInterval = fastDuration,
        changes: @MainActor () -> Void,
        completion: (@MainActor () -> Void)? = nil
    ) {
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            changes()
            completion?()
            return
        }

        NSAnimationContext.runAnimationGroup { context in
            context.duration = duration
            context.allowsImplicitAnimation = true
            context.timingFunction = CAMediaTimingFunction(controlPoints: 0.2, 0.0, 0.0, 1.0)
            changes()
        } completionHandler: {
            if let completion {
                MainActor.assumeIsolated {
                    completion()
                }
            }
        }
    }
}
