import Foundation

/// Central notification channel keeping every open browser window's `GUARD RELAXED`
/// badge synchronized immediately whenever the active security policy changes.
public enum SecurityPolicyBroadcast {
    public static let didChangeNotification = Notification.Name("com.projectprism.browser.securityPolicyDidChange")

    public static func postDidChange(center: NotificationCenter = .default) {
        center.post(name: didChangeNotification, object: nil)
    }
}
