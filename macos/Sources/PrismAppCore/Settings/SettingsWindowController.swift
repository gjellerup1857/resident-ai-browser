import AppKit
import PrismCoreService
import PrismSecurity
import SwiftUI

/// Native AppKit `NSWindowController` hosting the SwiftUI Settings page (`Cmd+,`).
@MainActor
public final class SettingsWindowController: NSWindowController {
    public static let defaultContentSize = NSSize(width: 900, height: 640)
    public static let minimumContentSize = NSSize(width: 760, height: 520)

    public let viewModel: SettingsViewModel

    public init(
        viewModel: SettingsViewModel,
        oraAISettingsContent: (() -> AnyView)? = nil,
        extensionsSettingsContent: (() -> AnyView)? = nil,
        profilesManagementContent: (() -> AnyView)? = nil
    ) {
        self.viewModel = viewModel

        let window = NSWindow()
        window.title = viewModel.selectedTab.pageTitle
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        window.setContentSize(Self.defaultContentSize)
        window.minSize = Self.minimumContentSize
        window.isReleasedWhenClosed = false
        window.center()

        super.init(window: window)

        let rootView = SettingsView(
            viewModel: viewModel,
            onTabSelected: { [weak self] selectedTab in
                self?.window?.title = selectedTab.pageTitle
            },
            oraAISettingsContent: oraAISettingsContent,
            extensionsSettingsContent: extensionsSettingsContent,
            profilesManagementContent: profilesManagementContent
        )
        let hostingController = NSHostingController(rootView: rootView)
        hostingController.sizingOptions = []
        window.contentViewController = hostingController
        window.setContentSize(Self.defaultContentSize)
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    public func present(selecting tab: SettingsTab? = nil) {
        if let tab {
            viewModel.selectedTab = tab
            viewModel.clearSearch()
        }
        window?.title = viewModel.selectedTab.pageTitle
        viewModel.hideAllRevealedPasswords()
        viewModel.refreshKeychainStatuses()
        viewModel.refreshSecurityPolicy()
        viewModel.refreshDefaultBrowserStatus()
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
    }
}
