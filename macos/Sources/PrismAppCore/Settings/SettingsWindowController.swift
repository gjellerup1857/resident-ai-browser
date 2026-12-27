import AppKit
import PrismCoreService
import PrismSecurity
import SwiftUI

/// Native AppKit `NSWindowController` hosting the SwiftUI Settings window (`Cmd+,`).
@MainActor
public final class SettingsWindowController: NSWindowController {
    public let viewModel: SettingsViewModel

    public init(viewModel: SettingsViewModel) {
        self.viewModel = viewModel

        let hostingController = NSHostingController(rootView: SettingsView(viewModel: viewModel))
        let window = NSWindow(contentViewController: hostingController)
        window.title = "Project Prism Settings"
        window.styleMask = [.titled, .closable, .miniaturizable]
        window.setContentSize(NSSize(width: 660, height: 560))
        window.isReleasedWhenClosed = false
        window.center()

        super.init(window: window)
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    public func present(selecting tab: SettingsTab? = nil) {
        if let tab {
            viewModel.selectedTab = tab
        }
        viewModel.refreshKeychainStatuses()
        viewModel.refreshSecurityPolicy()
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
    }
}
