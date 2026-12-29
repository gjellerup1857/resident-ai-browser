import AppKit
import SwiftUI

// MARK: - Decoupled Public Models

/// Three-way display mode for Project Prism's native macOS side panel rail inside the overflow menu.
public enum BraveSidebarMenuMode: String, CaseIterable, Sendable, Equatable {
    case on
    case autoHide
    case off

    public var displayTitle: String {
        switch self {
        case .on:
            return PrismL10n.t("overflow.sidebar.on")
        case .autoHide:
            return PrismL10n.t("overflow.sidebar.auto_hide")
        case .off:
            return PrismL10n.t("overflow.sidebar.off")
        }
    }

    public func displayTitle(language: PrismLanguage) -> String {
        switch self {
        case .on:
            return PrismL10n.t("overflow.sidebar.on", language: language)
        case .autoHide:
            return PrismL10n.t("overflow.sidebar.auto_hide", language: language)
        case .off:
            return PrismL10n.t("overflow.sidebar.off", language: language)
        }
    }
}

/// Lightweight entry describing a recently closed tab presented under the History submenu.
public struct ClosedTabMenuEntry: Identifiable, Sendable, Equatable {
    public let id: String
    public let title: String
    public let url: String

    public init(id: String, title: String, url: String) {
        self.id = id
        self.title = title
        self.url = url
    }
}

/// Snapshot of browser UI state rendered inside the Brave-style `☰` overflow menu popover.
public struct BraveOverflowMenuState: Sendable, Equatable {
    public var sidePanelMode: BraveSidebarMenuMode
    public var zoomPercent: Int
    public var isFullScreen: Bool
    public var isBookmarksBarVisible: Bool
    public var canReopenClosedTab: Bool
    public var isIncognitoWindow: Bool
    public var recentlyClosedTabs: [ClosedTabMenuEntry]
    public var recentHistory: [ImportedHistoryEntry]
    public var recentBookmarks: [ImportedBookmark]

    public init(
        sidePanelMode: BraveSidebarMenuMode = .autoHide,
        zoomPercent: Int = 100,
        isFullScreen: Bool = false,
        isBookmarksBarVisible: Bool = false,
        canReopenClosedTab: Bool = false,
        isIncognitoWindow: Bool = false,
        recentlyClosedTabs: [ClosedTabMenuEntry] = [],
        recentHistory: [ImportedHistoryEntry] = [],
        recentBookmarks: [ImportedBookmark] = []
    ) {
        self.sidePanelMode = sidePanelMode
        self.zoomPercent = max(25, min(500, zoomPercent))
        self.isFullScreen = isFullScreen
        self.isBookmarksBarVisible = isBookmarksBarVisible
        self.canReopenClosedTab = canReopenClosedTab
        self.isIncognitoWindow = isIncognitoWindow
        self.recentlyClosedTabs = recentlyClosedTabs
        self.recentHistory = recentHistory
        self.recentBookmarks = recentBookmarks
    }
}

/// Decoupled closure table dispatched by the Brave-style `☰` overflow menu popover.
public struct BraveOverflowMenuActions {
    public static let chromeWebStoreURL = "https://chromewebstore.google.com/"

    public var onNewTab: () -> Void
    public var onNewWindow: () -> Void
    public var onNewIncognitoWindow: () -> Void
    public var onSelectSidePanelMode: (BraveSidebarMenuMode) -> Void
    public var onOpenPasswords: () -> Void
    public var onOpenPaymentMethods: () -> Void
    public var onOpenAddresses: () -> Void
    public var onOpenHistoryPage: () -> Void
    public var onReopenClosedTab: () -> Void
    public var onOpenURL: (String) -> Void
    public var onToggleBookmarksBar: () -> Void
    public var onOpenBookmarksManager: () -> Void
    public var onBookmarkCurrentPage: () -> Void
    public var onOpenImportSettings: () -> Void
    public var onOpenDownloadsPage: () -> Void
    public var onOpenExtensionsPage: () -> Void
    public var onOpenClearBrowsingData: () -> Void
    public var onZoomOut: () -> Void
    public var onZoomIn: () -> Void
    public var onResetZoom: () -> Void
    public var onToggleFullScreen: () -> Void
    public var onPrint: () -> Void
    public var onFindInPage: () -> Void
    public var onCut: () -> Void
    public var onCopy: () -> Void
    public var onPaste: () -> Void
    public var onSavePageAs: () -> Void
    public var onCopyCurrentURL: () -> Void
    public var onShareCurrentPage: (NSView?) -> Void
    public var onOpenDevTools: () -> Void
    public var onViewPageSource: () -> Void
    public var onOpenTaskAndMemorySettings: () -> Void
    public var onOpenAbout: () -> Void
    public var onCheckForUpdates: () -> Void
    public var onOpenSettings: () -> Void
    public var onOpenOraAI: (() -> Void)?
    public var onOpenExtensionStore: (() -> Void)?
    public var onOpenProfiles: (() -> Void)?

    public init(
        onNewTab: @escaping () -> Void = {},
        onNewWindow: @escaping () -> Void = {},
        onNewIncognitoWindow: @escaping () -> Void = {},
        onSelectSidePanelMode: @escaping (BraveSidebarMenuMode) -> Void = { _ in },
        onOpenPasswords: @escaping () -> Void = {},
        onOpenPaymentMethods: @escaping () -> Void = {},
        onOpenAddresses: @escaping () -> Void = {},
        onOpenHistoryPage: @escaping () -> Void = {},
        onReopenClosedTab: @escaping () -> Void = {},
        onOpenURL: @escaping (String) -> Void = { _ in },
        onToggleBookmarksBar: @escaping () -> Void = {},
        onOpenBookmarksManager: @escaping () -> Void = {},
        onBookmarkCurrentPage: @escaping () -> Void = {},
        onOpenImportSettings: @escaping () -> Void = {},
        onOpenDownloadsPage: @escaping () -> Void = {},
        onOpenExtensionsPage: @escaping () -> Void = {},
        onOpenClearBrowsingData: @escaping () -> Void = {},
        onZoomOut: @escaping () -> Void = {},
        onZoomIn: @escaping () -> Void = {},
        onResetZoom: @escaping () -> Void = {},
        onToggleFullScreen: @escaping () -> Void = {},
        onPrint: @escaping () -> Void = {},
        onFindInPage: @escaping () -> Void = {},
        onCut: @escaping () -> Void = {},
        onCopy: @escaping () -> Void = {},
        onPaste: @escaping () -> Void = {},
        onSavePageAs: @escaping () -> Void = {},
        onCopyCurrentURL: @escaping () -> Void = {},
        onShareCurrentPage: @escaping (NSView?) -> Void = { _ in },
        onOpenDevTools: @escaping () -> Void = {},
        onViewPageSource: @escaping () -> Void = {},
        onOpenTaskAndMemorySettings: @escaping () -> Void = {},
        onOpenAbout: @escaping () -> Void = {},
        onCheckForUpdates: @escaping () -> Void = {},
        onOpenSettings: @escaping () -> Void = {},
        onOpenOraAI: (() -> Void)? = nil,
        onOpenExtensionStore: (() -> Void)? = nil,
        onOpenProfiles: (() -> Void)? = nil
    ) {
        self.onNewTab = onNewTab
        self.onNewWindow = onNewWindow
        self.onNewIncognitoWindow = onNewIncognitoWindow
        self.onSelectSidePanelMode = onSelectSidePanelMode
        self.onOpenPasswords = onOpenPasswords
        self.onOpenPaymentMethods = onOpenPaymentMethods
        self.onOpenAddresses = onOpenAddresses
        self.onOpenHistoryPage = onOpenHistoryPage
        self.onReopenClosedTab = onReopenClosedTab
        self.onOpenURL = onOpenURL
        self.onToggleBookmarksBar = onToggleBookmarksBar
        self.onOpenBookmarksManager = onOpenBookmarksManager
        self.onBookmarkCurrentPage = onBookmarkCurrentPage
        self.onOpenImportSettings = onOpenImportSettings
        self.onOpenDownloadsPage = onOpenDownloadsPage
        self.onOpenExtensionsPage = onOpenExtensionsPage
        self.onOpenClearBrowsingData = onOpenClearBrowsingData
        self.onZoomOut = onZoomOut
        self.onZoomIn = onZoomIn
        self.onResetZoom = onResetZoom
        self.onToggleFullScreen = onToggleFullScreen
        self.onPrint = onPrint
        self.onFindInPage = onFindInPage
        self.onCut = onCut
        self.onCopy = onCopy
        self.onPaste = onPaste
        self.onSavePageAs = onSavePageAs
        self.onCopyCurrentURL = onCopyCurrentURL
        self.onShareCurrentPage = onShareCurrentPage
        self.onOpenDevTools = onOpenDevTools
        self.onViewPageSource = onViewPageSource
        self.onOpenTaskAndMemorySettings = onOpenTaskAndMemorySettings
        self.onOpenAbout = onOpenAbout
        self.onCheckForUpdates = onCheckForUpdates
        self.onOpenSettings = onOpenSettings
        self.onOpenOraAI = onOpenOraAI
        self.onOpenExtensionStore = onOpenExtensionStore
        self.onOpenProfiles = onOpenProfiles
    }
}

// MARK: - Submenu Route & Observable Store

private enum BraveOverflowSubmenuPage: Equatable {
    case root
    case passwordsAndAutofill
    case history
    case bookmarksAndLists
    case extensions
    case findAndEdit
    case saveAndShare
    case moreTools
    case help

    func title(language: PrismLanguage) -> String {
        switch self {
        case .root:
            return ""
        case .passwordsAndAutofill:
            return PrismL10n.t("overflow.passwords_and_autofill", language: language)
        case .history:
            return PrismL10n.t("overflow.history", language: language)
        case .bookmarksAndLists:
            return PrismL10n.t("overflow.bookmarks_and_lists", language: language)
        case .extensions:
            return PrismL10n.t("overflow.extensions", language: language)
        case .findAndEdit:
            return PrismL10n.t("overflow.find_and_edit", language: language)
        case .saveAndShare:
            return PrismL10n.t("overflow.save_and_share", language: language)
        case .moreTools:
            return PrismL10n.t("overflow.more_tools", language: language)
        case .help:
            return PrismL10n.t("overflow.help", language: language)
        }
    }
}

@MainActor
private final class BraveOverflowMenuStore: ObservableObject {
    @Published var state: BraveOverflowMenuState
    @Published var activePage: BraveOverflowSubmenuPage = .root
    var actions: BraveOverflowMenuActions
    weak var anchorView: NSView?
    var onRequestClose: (() -> Void)?

    private static let zoomSteps: [Int] = [
        25, 33, 50, 67, 75, 80, 90, 100, 110, 125, 150, 175, 200, 250, 300, 400, 500,
    ]

    init(state: BraveOverflowMenuState, actions: BraveOverflowMenuActions) {
        self.state = state
        self.actions = actions
    }

    func selectSidePanelMode(_ mode: BraveSidebarMenuMode) {
        state.sidePanelMode = mode
        actions.onSelectSidePanelMode(mode)
    }

    func zoomOut() {
        let before = state.zoomPercent
        actions.onZoomOut()
        if state.zoomPercent == before {
            let next = Self.zoomSteps.last(where: { $0 < before }) ?? Self.zoomSteps.first ?? 25
            state.zoomPercent = next
        }
    }

    func zoomIn() {
        let before = state.zoomPercent
        actions.onZoomIn()
        if state.zoomPercent == before {
            let next = Self.zoomSteps.first(where: { $0 > before }) ?? Self.zoomSteps.last ?? 500
            state.zoomPercent = next
        }
    }

    func resetZoom() {
        let before = state.zoomPercent
        actions.onResetZoom()
        if state.zoomPercent == before && before != 100 {
            state.zoomPercent = 100
        }
    }

    func performAndClose(_ operation: () -> Void) {
        onRequestClose?()
        operation()
    }

    func performShareAndClose() {
        let sourceView = anchorView
        onRequestClose?()
        actions.onShareCurrentPage(sourceView)
    }

    func openOraAIAndClose() {
        onRequestClose?()
        if let onOpenOraAI = actions.onOpenOraAI {
            onOpenOraAI()
        } else {
            actions.onSelectSidePanelMode(.on)
        }
    }

    func openExtensionStoreAndClose() {
        onRequestClose?()
        if let onOpenExtensionStore = actions.onOpenExtensionStore {
            onOpenExtensionStore()
        } else {
            actions.onOpenURL(BraveOverflowMenuActions.chromeWebStoreURL)
        }
    }

    func openProfilesAndClose() {
        onRequestClose?()
        if let onOpenProfiles = actions.onOpenProfiles {
            onOpenProfiles()
        } else {
            actions.onOpenSettings()
        }
    }
}

// MARK: - AppKit NSPopover Controller

/// Pure native AppKit `NSPopover` controller hosting the Brave-style `☰` overflow menu.
@MainActor
public final class BraveOverflowMenuPopoverController: NSObject, NSPopoverDelegate {
    public static let menuWidth: CGFloat = 296

    /// Exhaustive list of visible menu titles across the primary menu and all submenus
    /// in the active language, exposed for deterministic unit verification.
    public static var visibleMenuItemTitles: [String] {
        visibleMenuItemTitles(language: BrowserLocalization.shared.currentLanguage)
    }

    /// Exhaustive list of visible menu titles for a specific `language`.
    public static func visibleMenuItemTitles(language: PrismLanguage) -> [String] {
        let l10n: (String) -> String = { PrismL10n.t($0, language: language) }
        return [
            // Group 1
            l10n("overflow.new_tab"),
            l10n("overflow.new_window"),
            l10n("overflow.new_incognito_window"),
            l10n("overflow.profiles"),
            // Group 2
            l10n("overflow.ora_ai"),
            l10n("overflow.sidebar"),
            l10n("overflow.sidebar.on"),
            l10n("overflow.sidebar.auto_hide"),
            l10n("overflow.sidebar.off"),
            // Group 3
            l10n("overflow.passwords_and_autofill"),
            l10n("overflow.password_manager"),
            l10n("overflow.payment_methods"),
            l10n("overflow.addresses"),
            l10n("overflow.history"),
            l10n("overflow.history_full"),
            l10n("overflow.reopen_closed_tab"),
            l10n("overflow.bookmarks_and_lists"),
            l10n("overflow.show_bookmarks_bar"),
            l10n("overflow.hide_bookmarks_bar"),
            l10n("overflow.bookmark_manager"),
            l10n("overflow.bookmark_this_tab"),
            l10n("overflow.import_bookmarks"),
            l10n("overflow.downloads"),
            l10n("overflow.extensions"),
            l10n("overflow.manage_extensions"),
            l10n("overflow.extension_store"),
            l10n("overflow.delete_browsing_data"),
            // Group 4
            l10n("overflow.zoom"),
            // Group 5
            l10n("overflow.print"),
            l10n("overflow.find_and_edit"),
            l10n("overflow.find"),
            l10n("overflow.cut"),
            l10n("overflow.copy"),
            l10n("overflow.paste"),
            l10n("overflow.save_and_share"),
            l10n("overflow.save_page_as"),
            l10n("overflow.copy_link"),
            l10n("overflow.share"),
            l10n("overflow.more_tools"),
            l10n("overflow.developer_tools"),
            l10n("overflow.view_page_source"),
            l10n("overflow.task_and_memory"),
            // Group 6
            l10n("overflow.help"),
            l10n("overflow.about"),
            l10n("overflow.check_for_updates"),
            l10n("overflow.settings"),
        ]
    }

    private let popover: NSPopover
    private let store: BraveOverflowMenuStore
    private var hostingController: NSHostingController<BraveOverflowMenuContentView>?

    public var isShown: Bool {
        popover.isShown
    }

    public override init() {
        self.popover = NSPopover()
        self.store = BraveOverflowMenuStore(
            state: BraveOverflowMenuState(),
            actions: BraveOverflowMenuActions()
        )
        super.init()
        popover.behavior = .transient
        popover.animates = true
        popover.delegate = self
        store.onRequestClose = { [weak self] in
            self?.close()
        }
    }

    public func present(
        relativeTo positioningRect: NSRect,
        of positioningView: NSView,
        preferredEdge: NSRectEdge = .minY,
        state: BraveOverflowMenuState,
        actions: BraveOverflowMenuActions
    ) {
        store.state = state
        store.actions = actions
        store.activePage = .root
        store.anchorView = positioningView

        let controller: NSHostingController<BraveOverflowMenuContentView>
        if let existing = hostingController {
            controller = existing
        } else {
            let created = NSHostingController(
                rootView: BraveOverflowMenuContentView(store: store)
            )
            if #available(macOS 13.0, *) {
                created.sizingOptions = .preferredContentSize
            }
            hostingController = created
            controller = created
        }

        popover.contentViewController = controller
        controller.view.layoutSubtreeIfNeeded()
        let fittingSize = controller.view.fittingSize
        popover.contentSize = NSSize(
            width: Self.menuWidth,
            height: max(360, fittingSize.height)
        )
        popover.show(
            relativeTo: positioningRect,
            of: positioningView,
            preferredEdge: preferredEdge
        )
    }

    public func update(state: BraveOverflowMenuState) {
        store.state = state
    }

    public func close() {
        if popover.isShown {
            popover.performClose(nil)
        }
    }

    public func popoverDidClose(_ notification: Notification) {
        store.activePage = .root
    }
}

// MARK: - Palette

private struct BraveOverflowMenuPalette {
    let colorScheme: ColorScheme

    var isDark: Bool { colorScheme == .dark }

    var background: Color {
        isDark ? Color(menuHex: 0x1E1F24) : Color(menuHex: 0xFFFFFF)
    }

    var border: Color {
        isDark ? Color(menuHex: 0x32343D) : Color(menuHex: 0xD8DCE6)
    }

    var divider: Color {
        isDark ? Color(menuHex: 0x2E3038) : Color(menuHex: 0xE6E9F0)
    }

    var hoverFill: Color {
        isDark ? Color(menuHex: 0x2D303A) : Color(menuHex: 0xEFF1F6)
    }

    var primaryText: Color {
        isDark ? Color.white.opacity(0.93) : Color(menuHex: 0x1B1D24)
    }

    var secondaryText: Color {
        isDark ? Color(menuHex: 0x9599A8) : Color(menuHex: 0x676D7C)
    }

    var disabledText: Color {
        isDark ? Color.white.opacity(0.32) : Color(menuHex: 0xA8AEBC)
    }

    var iconColor: Color {
        isDark ? Color.white.opacity(0.84) : Color(menuHex: 0x2F3440)
    }

    var segmentedTrackFill: Color {
        isDark ? Color(menuHex: 0x16171B) : Color(menuHex: 0xF3F5F9)
    }

    var segmentedBorder: Color {
        isDark ? Color(menuHex: 0x383B47) : Color(menuHex: 0xD2D6E2)
    }

    var accentPurple: Color {
        Color(menuHex: 0x737ADE)
    }

    var zoomButtonBorder: Color {
        isDark ? Color(menuHex: 0x3A3D49) : Color(menuHex: 0xD5D9E4)
    }
}

// MARK: - SwiftUI Menu Content

private struct BraveOverflowMenuContentView: View {
    @ObservedObject var store: BraveOverflowMenuStore
    @ObservedObject private var localization = BrowserLocalization.shared
    @Environment(\.colorScheme) private var colorScheme

    private var palette: BraveOverflowMenuPalette {
        BraveOverflowMenuPalette(colorScheme: colorScheme)
    }

    private func t(_ key: String) -> String {
        localization.t(key)
    }

    var body: some View {
        ZStack {
            if store.activePage == .root {
                rootMenuPage
                    .transition(.asymmetric(
                        insertion: .move(edge: .leading).combined(with: .opacity),
                        removal: .move(edge: .leading).combined(with: .opacity)
                    ))
            } else {
                submenuPage(for: store.activePage)
                    .transition(.asymmetric(
                        insertion: .move(edge: .trailing).combined(with: .opacity),
                        removal: .move(edge: .trailing).combined(with: .opacity)
                    ))
            }
        }
        .animation(.easeOut(duration: 0.16), value: store.activePage)
        .frame(width: BraveOverflowMenuPopoverController.menuWidth)
        .background(palette.background)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(palette.border, lineWidth: 1)
        )
    }

    // MARK: - Primary Root Menu (Groups 1..6)

    private var rootMenuPage: some View {
        VStack(spacing: 0) {
            // Group 1: Tabs, Windows & Profiles
            menuRow(symbol: "plus.square", title: t("overflow.new_tab"), shortcut: "⌘T") {
                store.performAndClose { store.actions.onNewTab() }
            }
            menuRow(symbol: "macwindow.badge.plus", title: t("overflow.new_window"), shortcut: "⌘N") {
                store.performAndClose { store.actions.onNewWindow() }
            }
            menuRow(symbol: "eyeglasses", title: t("overflow.new_incognito_window"), shortcut: "⇧⌘N") {
                store.performAndClose { store.actions.onNewIncognitoWindow() }
            }
            menuRow(symbol: "person.crop.circle", title: t("overflow.profiles")) {
                store.openProfilesAndClose()
            }

            menuDivider

            // Group 2: Ora AI & Sidebar 3-Way Segmented Row
            menuRow(symbol: "sparkles", title: t("overflow.ora_ai")) {
                store.openOraAIAndClose()
            }
            sidebarModeControlRow

            menuDivider

            // Group 3: Passwords, History, Bookmarks, Downloads, Extensions, Clear Data
            submenuTriggerRow(symbol: "key.horizontal", title: t("overflow.passwords_and_autofill"), destination: .passwordsAndAutofill)
            submenuTriggerRow(symbol: "clock.arrow.circlepath", title: t("overflow.history"), destination: .history)
            submenuTriggerRow(symbol: "star", title: t("overflow.bookmarks_and_lists"), destination: .bookmarksAndLists)
            menuRow(symbol: "arrow.down.circle", title: t("overflow.downloads"), shortcut: "⌥⌘L") {
                store.performAndClose { store.actions.onOpenDownloadsPage() }
            }
            submenuTriggerRow(symbol: "puzzlepiece.extension", title: t("overflow.extensions"), destination: .extensions)
            menuRow(symbol: "trash", title: t("overflow.delete_browsing_data"), shortcut: "⇧⌘⌫") {
                store.performAndClose { store.actions.onOpenClearBrowsingData() }
            }

            menuDivider

            // Group 4: Zoom & Full Screen Inline Row
            zoomAndFullScreenRow

            menuDivider

            // Group 5: Print, Find & Edit, Save & Share, More Tools
            menuRow(symbol: "printer", title: t("overflow.print"), shortcut: "⌘P") {
                store.performAndClose { store.actions.onPrint() }
            }
            submenuTriggerRow(symbol: "doc.text.magnifyingglass", title: t("overflow.find_and_edit"), destination: .findAndEdit)
            submenuTriggerRow(symbol: "square.and.arrow.up", title: t("overflow.save_and_share"), destination: .saveAndShare)
            submenuTriggerRow(symbol: "wrench.and.screwdriver", title: t("overflow.more_tools"), destination: .moreTools)

            menuDivider

            // Group 6: Help & Settings
            submenuTriggerRow(symbol: "questionmark.circle", title: t("overflow.help"), destination: .help)
            menuRow(symbol: "gearshape", title: t("overflow.settings"), shortcut: "⌘,") {
                store.performAndClose { store.actions.onOpenSettings() }
            }
        }
        .padding(.vertical, 6)
    }

    // MARK: - Group 2: Inline Sidebar Segmented Control

    private var sidebarModeControlRow: some View {
        HStack(spacing: 8) {
            Image(systemName: "sidebar.right")
                .font(.system(size: 13.5, weight: .regular))
                .foregroundStyle(palette.iconColor)
                .frame(width: 18, alignment: .center)

            Text(t("overflow.sidebar"))
                .font(.system(size: 13, weight: .regular))
                .foregroundStyle(palette.primaryText)
                .lineLimit(1)

            Spacer(minLength: 4)

            HStack(spacing: 2) {
                ForEach(BraveSidebarMenuMode.allCases, id: \.self) { mode in
                    let isSelected = store.state.sidePanelMode == mode
                    Button {
                        store.selectSidePanelMode(mode)
                    } label: {
                        Text(mode.displayTitle(language: localization.currentLanguage))
                            .font(.system(size: 11, weight: isSelected ? .semibold : .regular))
                            .foregroundStyle(isSelected ? Color.white : palette.secondaryText)
                            .padding(.horizontal, 7)
                            .frame(height: 21)
                            .background(
                                RoundedRectangle(cornerRadius: 5.5, style: .continuous)
                                    .fill(isSelected ? palette.accentPurple : Color.clear)
                            )
                            .contentShape(RoundedRectangle(cornerRadius: 5.5, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(2)
            .background(
                RoundedRectangle(cornerRadius: 7.5, style: .continuous)
                    .fill(palette.segmentedTrackFill)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 7.5, style: .continuous)
                    .stroke(palette.segmentedBorder, lineWidth: 1)
            )
        }
        .padding(.horizontal, 12)
        .frame(height: 33)
    }

    // MARK: - Group 4: Inline Zoom & Full Screen Control

    private var zoomAndFullScreenRow: some View {
        HStack(spacing: 8) {
            Image(systemName: "plus.magnifyingglass")
                .font(.system(size: 13.5, weight: .regular))
                .foregroundStyle(palette.iconColor)
                .frame(width: 18, alignment: .center)

            Text(t("overflow.zoom"))
                .font(.system(size: 13, weight: .regular))
                .foregroundStyle(palette.primaryText)
                .lineLimit(1)

            Spacer(minLength: 6)

            HStack(spacing: 4) {
                BraveOverflowIconActionButton(
                    symbol: "minus",
                    helpText: t("overflow.zoom_out"),
                    palette: palette
                ) {
                    store.zoomOut()
                }

                BraveOverflowZoomPercentButton(
                    percent: store.state.zoomPercent,
                    helpText: t("overflow.zoom_reset_help"),
                    palette: palette
                ) {
                    store.resetZoom()
                }

                BraveOverflowIconActionButton(
                    symbol: "plus",
                    helpText: t("overflow.zoom_in"),
                    palette: palette
                ) {
                    store.zoomIn()
                }
            }

            Rectangle()
                .fill(palette.divider)
                .frame(width: 1, height: 18)
                .padding(.horizontal, 2)

            BraveOverflowIconActionButton(
                symbol: store.state.isFullScreen
                    ? "arrow.down.right.and.arrow.up.left"
                    : "arrow.up.left.and.arrow.down.right",
                helpText: store.state.isFullScreen ? t("overflow.exit_fullscreen") : t("overflow.enter_fullscreen"),
                palette: palette
            ) {
                store.performAndClose { store.actions.onToggleFullScreen() }
            }
        }
        .padding(.horizontal, 12)
        .frame(height: 33)
    }

    // MARK: - Submenu Pages

    @ViewBuilder
    private func submenuPage(for page: BraveOverflowSubmenuPage) -> some View {
        VStack(spacing: 0) {
            submenuHeader(title: page.title(language: localization.currentLanguage))
            menuDivider

            switch page {
            case .root:
                EmptyView()

            case .passwordsAndAutofill:
                VStack(spacing: 0) {
                    menuRow(symbol: "key.fill", title: t("overflow.password_manager")) {
                        store.performAndClose { store.actions.onOpenPasswords() }
                    }
                    menuRow(symbol: "creditcard", title: t("overflow.payment_methods")) {
                        store.performAndClose { store.actions.onOpenPaymentMethods() }
                    }
                    menuRow(symbol: "house", title: t("overflow.addresses")) {
                        store.performAndClose { store.actions.onOpenAddresses() }
                    }
                }
                .padding(.vertical, 6)

            case .history:
                ScrollView(.vertical, showsIndicators: true) {
                    VStack(spacing: 0) {
                        menuRow(symbol: "clock", title: t("overflow.history_full"), shortcut: "⌘Y") {
                            store.performAndClose { store.actions.onOpenHistoryPage() }
                        }
                        menuRow(
                            symbol: "arrow.uturn.backward.square",
                            title: t("overflow.reopen_closed_tab"),
                            shortcut: "⇧⌘T",
                            isEnabled: store.state.canReopenClosedTab
                        ) {
                            store.performAndClose { store.actions.onReopenClosedTab() }
                        }

                        if !store.state.recentlyClosedTabs.isEmpty {
                            menuDivider
                            submenuSectionLabel(t("overflow.recently_closed"))
                            ForEach(store.state.recentlyClosedTabs.prefix(6)) { tab in
                                menuURLRow(
                                    symbol: "macwindow",
                                    title: tab.title,
                                    url: tab.url
                                )
                            }
                        }

                        menuDivider
                        submenuSectionLabel(t("overflow.recent_visits"))

                        if store.state.recentHistory.isEmpty {
                            submenuEmptyHint(t("overflow.no_recent_history"))
                        } else {
                            ForEach(Array(store.state.recentHistory.prefix(10).enumerated()), id: \.offset) { _, entry in
                                menuURLRow(
                                    symbol: "globe",
                                    title: entry.title,
                                    url: entry.url
                                )
                            }
                        }
                    }
                    .padding(.vertical, 6)
                }
                .frame(maxHeight: 440)

            case .bookmarksAndLists:
                ScrollView(.vertical, showsIndicators: true) {
                    VStack(spacing: 0) {
                        menuRow(
                            symbol: store.state.isBookmarksBarVisible ? "checkmark.square" : "rectangle.topthird.inset.filled",
                            title: store.state.isBookmarksBarVisible ? t("overflow.hide_bookmarks_bar") : t("overflow.show_bookmarks_bar"),
                            shortcut: "⇧⌘B"
                        ) {
                            store.performAndClose { store.actions.onToggleBookmarksBar() }
                        }
                        menuRow(symbol: "books.vertical", title: t("overflow.bookmark_manager"), shortcut: "⌥⌘B") {
                            store.performAndClose { store.actions.onOpenBookmarksManager() }
                        }
                        menuRow(symbol: "bookmark.fill", title: t("overflow.bookmark_this_tab"), shortcut: "⌘D") {
                            store.performAndClose { store.actions.onBookmarkCurrentPage() }
                        }
                        menuRow(symbol: "square.and.arrow.down", title: t("overflow.import_bookmarks")) {
                            store.performAndClose { store.actions.onOpenImportSettings() }
                        }

                        menuDivider
                        submenuSectionLabel(t("overflow.saved_bookmarks"))

                        if store.state.recentBookmarks.isEmpty {
                            submenuEmptyHint(t("overflow.no_bookmarks"))
                        } else {
                            ForEach(Array(store.state.recentBookmarks.prefix(12).enumerated()), id: \.offset) { _, bookmark in
                                menuURLRow(
                                    symbol: "star.fill",
                                    title: bookmark.title,
                                    url: bookmark.url
                                )
                            }
                        }
                    }
                    .padding(.vertical, 6)
                }
                .frame(maxHeight: 440)

            case .extensions:
                VStack(spacing: 0) {
                    menuRow(symbol: "puzzlepiece.extension", title: t("overflow.manage_extensions")) {
                        store.performAndClose { store.actions.onOpenExtensionsPage() }
                    }
                    menuRow(symbol: "bag", title: t("overflow.extension_store")) {
                        store.openExtensionStoreAndClose()
                    }
                }
                .padding(.vertical, 6)

            case .findAndEdit:
                VStack(spacing: 0) {
                    menuRow(symbol: "magnifyingglass", title: t("overflow.find"), shortcut: "⌘F") {
                        store.performAndClose { store.actions.onFindInPage() }
                    }
                    menuDivider
                    menuRow(symbol: "scissors", title: t("overflow.cut"), shortcut: "⌘X") {
                        store.performAndClose { store.actions.onCut() }
                    }
                    menuRow(symbol: "doc.on.doc", title: t("overflow.copy"), shortcut: "⌘C") {
                        store.performAndClose { store.actions.onCopy() }
                    }
                    menuRow(symbol: "doc.on.clipboard", title: t("overflow.paste"), shortcut: "⌘V") {
                        store.performAndClose { store.actions.onPaste() }
                    }
                }
                .padding(.vertical, 6)

            case .saveAndShare:
                VStack(spacing: 0) {
                    menuRow(symbol: "arrow.down.doc", title: t("overflow.save_page_as"), shortcut: "⌘S") {
                        store.performAndClose { store.actions.onSavePageAs() }
                    }
                    menuRow(symbol: "link", title: t("overflow.copy_link")) {
                        store.performAndClose { store.actions.onCopyCurrentURL() }
                    }
                    menuRow(symbol: "square.and.arrow.up", title: t("overflow.share")) {
                        store.performShareAndClose()
                    }
                }
                .padding(.vertical, 6)

            case .moreTools:
                VStack(spacing: 0) {
                    menuRow(symbol: "chevron.left.forwardslash.chevron.right", title: t("overflow.developer_tools"), shortcut: "⌥⌘I") {
                        store.performAndClose { store.actions.onOpenDevTools() }
                    }
                    menuRow(symbol: "doc.plaintext", title: t("overflow.view_page_source"), shortcut: "⌥⌘U") {
                        store.performAndClose { store.actions.onViewPageSource() }
                    }
                    menuDivider
                    menuRow(symbol: "memorychip", title: t("overflow.task_and_memory")) {
                        store.performAndClose { store.actions.onOpenTaskAndMemorySettings() }
                    }
                }
                .padding(.vertical, 6)

            case .help:
                VStack(spacing: 0) {
                    menuRow(symbol: "info.circle", title: t("overflow.about")) {
                        store.performAndClose { store.actions.onOpenAbout() }
                    }
                    menuRow(symbol: "arrow.triangle.2.circlepath", title: t("overflow.check_for_updates")) {
                        store.performAndClose { store.actions.onCheckForUpdates() }
                    }
                }
                .padding(.vertical, 6)
            }
        }
    }

    private func submenuHeader(title: String) -> some View {
        HStack(spacing: 8) {
            BraveOverflowBackButton(title: t("overflow.back"), palette: palette) {
                store.activePage = .root
            }

            Spacer(minLength: 4)

            Text(title)
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(palette.primaryText)
                .lineLimit(1)
        }
        .padding(.horizontal, 10)
        .frame(height: 36)
    }

    private func submenuSectionLabel(_ title: String) -> some View {
        HStack {
            Text(title)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(palette.secondaryText)
            Spacer()
        }
        .padding(.horizontal, 14)
        .padding(.top, 6)
        .padding(.bottom, 3)
    }

    private func submenuEmptyHint(_ text: String) -> some View {
        HStack {
            Text(text)
                .font(.system(size: 12))
                .foregroundStyle(palette.secondaryText)
            Spacer()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
    }

    private func menuURLRow(symbol: String, title: String, url: String) -> some View {
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let displayTitle = cleanTitle.isEmpty ? AddressBarInputResolver.displayTitle(for: url) : cleanTitle
        let host = URL(string: url)?.host

        return BraveOverflowMenuRow(
            symbol: symbol,
            title: displayTitle,
            subtitle: host,
            shortcut: nil,
            showsDisclosure: false,
            isEnabled: true,
            palette: palette
        ) {
            store.performAndClose { store.actions.onOpenURL(url) }
        }
    }

    // MARK: - Row Builders

    private func menuRow(
        symbol: String,
        title: String,
        shortcut: String? = nil,
        isEnabled: Bool = true,
        action: @escaping () -> Void
    ) -> some View {
        BraveOverflowMenuRow(
            symbol: symbol,
            title: title,
            subtitle: nil,
            shortcut: shortcut,
            showsDisclosure: false,
            isEnabled: isEnabled,
            palette: palette,
            action: action
        )
    }

    private func submenuTriggerRow(
        symbol: String,
        title: String,
        destination: BraveOverflowSubmenuPage
    ) -> some View {
        BraveOverflowMenuRow(
            symbol: symbol,
            title: title,
            subtitle: nil,
            shortcut: nil,
            showsDisclosure: true,
            isEnabled: true,
            palette: palette
        ) {
            store.activePage = destination
        }
    }

    private var menuDivider: some View {
        Rectangle()
            .fill(palette.divider)
            .frame(height: 1)
            .padding(.vertical, 5)
    }
}

// MARK: - Reusable Menu Row Components

private struct BraveOverflowMenuRow: View {
    let symbol: String
    let title: String
    let subtitle: String?
    let shortcut: String?
    let showsDisclosure: Bool
    let isEnabled: Bool
    let palette: BraveOverflowMenuPalette
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: symbol)
                    .font(.system(size: 13.5, weight: .regular))
                    .foregroundStyle(isEnabled ? palette.iconColor : palette.disabledText)
                    .frame(width: 18, alignment: .center)

                if let subtitle, !subtitle.isEmpty {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(title)
                            .font(.system(size: 12.5, weight: .regular))
                            .foregroundStyle(isEnabled ? palette.primaryText : palette.disabledText)
                            .lineLimit(1)
                            .truncationMode(.tail)
                        Text(subtitle)
                            .font(.system(size: 10.5))
                            .foregroundStyle(palette.secondaryText)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                } else {
                    Text(title)
                        .font(.system(size: 13, weight: .regular))
                        .foregroundStyle(isEnabled ? palette.primaryText : palette.disabledText)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }

                Spacer(minLength: 8)

                if let shortcut, !shortcut.isEmpty {
                    Text(shortcut)
                        .font(.system(size: 11.5, weight: .regular, design: .monospaced))
                        .foregroundStyle(isEnabled ? palette.secondaryText : palette.disabledText)
                        .lineLimit(1)
                } else if showsDisclosure {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(palette.secondaryText)
                }
            }
            .padding(.horizontal, 12)
            .frame(height: subtitle == nil ? 31 : 38)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(isHovered && isEnabled ? palette.hoverFill : Color.clear)
                    .padding(.horizontal, 4)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!isEnabled)
        .onHover { hovering in
            isHovered = hovering
        }
    }
}

private struct BraveOverflowBackButton: View {
    let title: String
    let palette: BraveOverflowMenuPalette
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: "chevron.left")
                    .font(.system(size: 11, weight: .semibold))
                Text(title)
                    .font(.system(size: 12.5, weight: .medium))
            }
            .foregroundStyle(palette.primaryText)
            .padding(.horizontal, 8)
            .frame(height: 26)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(isHovered ? palette.hoverFill : Color.clear)
            )
            .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            isHovered = hovering
        }
    }
}

private struct BraveOverflowIconActionButton: View {
    let symbol: String
    let helpText: String
    let palette: BraveOverflowMenuPalette
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(palette.primaryText)
                .frame(width: 24, height: 22)
                .background(
                    RoundedRectangle(cornerRadius: 5.5, style: .continuous)
                        .fill(isHovered ? palette.hoverFill : Color.clear)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 5.5, style: .continuous)
                        .stroke(palette.zoomButtonBorder, lineWidth: 1)
                )
                .contentShape(RoundedRectangle(cornerRadius: 5.5, style: .continuous))
        }
        .buttonStyle(.plain)
        .help(helpText)
        .onHover { hovering in
            isHovered = hovering
        }
    }
}

private struct BraveOverflowZoomPercentButton: View {
    let percent: Int
    let helpText: String
    let palette: BraveOverflowMenuPalette
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            Text("\(percent)%")
                .font(.system(size: 11.5, weight: .medium).monospacedDigit())
                .foregroundStyle(palette.primaryText)
                .frame(minWidth: 42, minHeight: 22)
                .padding(.horizontal, 4)
                .background(
                    RoundedRectangle(cornerRadius: 5.5, style: .continuous)
                        .fill(isHovered ? palette.hoverFill : Color.clear)
                )
                .contentShape(RoundedRectangle(cornerRadius: 5.5, style: .continuous))
        }
        .buttonStyle(.plain)
        .help(helpText)
        .onHover { hovering in
            isHovered = hovering
        }
    }
}

private extension Color {
    init(menuHex hex: UInt32, alpha: Double = 1.0) {
        let r = Double((hex >> 16) & 0xFF) / 255.0
        let g = Double((hex >> 8) & 0xFF) / 255.0
        let b = Double(hex & 0xFF) / 255.0
        self.init(.sRGB, red: r, green: g, blue: b, opacity: alpha)
    }
}
