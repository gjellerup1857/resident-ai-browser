import AppKit
import Foundation

/// Standard macOS Responder Chain action selectors implemented by BrowserWindowController and AppDelegate.
@MainActor
@objc public protocol BrowserMenuActions: AnyObject {
    @objc optional func prismNewWindow(_ sender: Any?)
    @objc optional func prismNewIncognitoWindow(_ sender: Any?)
    @objc optional func prismNewTab(_ sender: Any?)
    @objc optional func prismCloseTab(_ sender: Any?)
    @objc optional func prismReopenClosedTab(_ sender: Any?)
    @objc optional func prismBookmarkCurrentPage(_ sender: Any?)
    @objc optional func prismFocusAddressBar(_ sender: Any?)
    @objc optional func prismReloadPage(_ sender: Any?)
    @objc optional func prismStopLoading(_ sender: Any?)
    @objc optional func prismGoBack(_ sender: Any?)
    @objc optional func prismGoForward(_ sender: Any?)
    @objc optional func prismSelectTabByShortcut(_ sender: Any?)
    @objc optional func prismSelectNextTab(_ sender: Any?)
    @objc optional func prismSelectPreviousTab(_ sender: Any?)
    @objc optional func prismZoomIn(_ sender: Any?)
    @objc optional func prismZoomOut(_ sender: Any?)
    @objc optional func prismResetZoom(_ sender: Any?)
    @objc optional func prismOpenFindBar(_ sender: Any?)
    @objc optional func prismToggleBookmarksBar(_ sender: Any?)
    @objc optional func prismToggleSidePanel(_ sender: Any?)
    @objc optional func prismOpenOraAI(_ sender: Any?)
    @objc optional func prismOpenHistoryURL(_ sender: Any?)
    @objc optional func prismOpenHistoryPage(_ sender: Any?)
    @objc optional func prismOpenBookmarksManager(_ sender: Any?)
    @objc optional func prismOpenDownloadsPage(_ sender: Any?)
    @objc optional func prismOpenExtensionsSettings(_ sender: Any?)
    @objc optional func prismOpenExtensionStore(_ sender: Any?)
    @objc optional func prismOpenProfiles(_ sender: Any?)
    @objc optional func prismOpenClearBrowsingData(_ sender: Any?)
    @objc optional func prismPrintPage(_ sender: Any?)
    @objc optional func prismSavePageAs(_ sender: Any?)
    @objc optional func prismCopyCurrentURL(_ sender: Any?)
    @objc optional func prismOpenDevTools(_ sender: Any?)
    @objc optional func prismOpenDevToolsConsole(_ sender: Any?)
    @objc optional func prismInspectElement(_ sender: Any?)
    @objc optional func prismToggleDeviceToolbar(_ sender: Any?)
    @objc optional func prismViewPageSource(_ sender: Any?)
    @objc optional func prismToggleFullScreen(_ sender: Any?)
    @objc optional func prismOpenMigrationSettings(_ sender: Any?)
    @objc optional func prismOpenSettings(_ sender: Any?)
    @objc optional func checkForUpdates(_ sender: Any?)
    @objc optional func prismEmergencyCancelAgent(_ sender: Any?)
}

/// Constructs the native macOS menu bar and the Brave-style toolbar overflow (`☰`) `NSMenu`
/// with full Chromium/Brave keyboard shortcuts and live multi-language synchronization.
@MainActor
public enum BrowserMenuBuilder {
    /// Canonical `BrowserMenuActions` selector for every `DeveloperShortcutAction`.
    public static func menuActionSelector(for action: DeveloperShortcutAction) -> Selector {
        switch action {
        case .toggleDevTools:
            return #selector(BrowserMenuActions.prismOpenDevTools(_:))
        case .openConsole:
            return #selector(BrowserMenuActions.prismOpenDevToolsConsole(_:))
        case .inspectElement:
            return #selector(BrowserMenuActions.prismInspectElement(_:))
        case .toggleDeviceToolbar:
            return #selector(BrowserMenuActions.prismToggleDeviceToolbar(_:))
        case .viewPageSource:
            return #selector(BrowserMenuActions.prismViewPageSource(_:))
        case .printPage:
            return #selector(BrowserMenuActions.prismPrintPage(_:))
        case .savePage:
            return #selector(BrowserMenuActions.prismSavePageAs(_:))
        }
    }

    /// Localized title for the View -> Developer submenu across all 4 supported UI languages.
    public static func developerSubmenuTitle(for language: PrismLanguage) -> String {
        switch language {
        case .zhHant:
            return "開發人員"
        case .zhHans:
            return "开发者"
        case .english:
            return "Developer"
        case .japanese:
            return "デベロッパー"
        }
    }

    /// Builds the localized View -> Developer submenu exposing the 5 DevTools/View-Source
    /// shortcuts (`⌥⌘I`, `⌥⌘J`, `⌘⇧C`, `⌘⇧M`, `⌥⌘U`), complementing File menu's `⌘P` and `⌘S`
    /// so all 7 `DeveloperShortcutAction` shortcuts are live in the macOS menu bar with zero conflicts.
    public static func makeDeveloperSubmenu(
        language: PrismLanguage,
        target: AnyObject?
    ) -> NSMenu {
        let submenu = NSMenu(title: developerSubmenuTitle(for: language))
        let developerActions: [DeveloperShortcutAction] = [
            .toggleDevTools,
            .openConsole,
            .inspectElement,
            .toggleDeviceToolbar,
            .viewPageSource,
        ]
        for action in developerActions {
            if action == .viewPageSource {
                submenu.addItem(.separator())
            }
            let menuItem = NSMenuItem(
                title: action.title(for: language),
                action: menuActionSelector(for: action),
                keyEquivalent: action.keyEquivalent
            )
            menuItem.keyEquivalentModifierMask = action.modifierFlags
            menuItem.target = target
            submenu.addItem(menuItem)
        }
        return submenu
    }

    /// Builds the localized macOS top menu bar using the current `BrowserLocalization` language.
    public static func makeMainMenu() -> NSMenu {
        makeMainMenu(language: nil, target: nil)
    }

    /// Builds the localized macOS top menu bar for an optional explicit `language` and `target`.
    public static func makeMainMenu(
        language: PrismLanguage?,
        target: AnyObject? = nil
    ) -> NSMenu {
        let resolvedLanguage = language ?? BrowserLocalization.shared.currentLanguage
        let mainMenu = NSMenu(title: "MainMenu")

        mainMenu.addItem(makeApplicationMenuItem(language: resolvedLanguage, target: target))
        mainMenu.addItem(makeFileMenuItem(language: resolvedLanguage, target: target))
        mainMenu.addItem(makeEditMenuItem(language: resolvedLanguage, target: target))
        mainMenu.addItem(makeViewMenuItem(language: resolvedLanguage, target: target))
        mainMenu.addItem(makeHistoryMenuItem(language: resolvedLanguage, target: target))
        mainMenu.addItem(makeBookmarksMenuItem(language: resolvedLanguage, target: target))
        mainMenu.addItem(makeWindowMenuItem(language: resolvedLanguage, target: target))

        return mainMenu
    }

    /// Immediately rebuilds and hot-swaps `NSApplication.mainMenu` (and `windowsMenu`)
    /// without restarting the application when the user switches browser UI language.
    @discardableResult
    public static func rebuildMainMenu(
        target: AnyObject? = nil,
        language: PrismLanguage? = nil,
        application: NSApplication? = nil
    ) -> NSMenu {
        let targetApp = application ?? NSApp
        let menu = makeMainMenu(language: language, target: target)
        targetApp?.mainMenu = menu
        if let windowSubmenu = menu.items.last?.submenu {
            targetApp?.windowsMenu = windowSubmenu
        }
        return menu
    }

    /// Installs an observer that automatically hot-reloads the macOS top menu bar whenever
    /// `.prismLocaleDidChange` fires. Retain the returned token for the app lifetime.
    public static func installLiveLocaleMenuUpdates(
        target: AnyObject? = nil,
        notificationCenter: NotificationCenter = .default,
        application: NSApplication? = nil
    ) -> NSObjectProtocol {
        final class WeakMenuUpdateContext: @unchecked Sendable {
            weak var target: AnyObject?
            weak var application: NSApplication?

            init(target: AnyObject?, application: NSApplication?) {
                self.target = target
                self.application = application
            }
        }

        let context = WeakMenuUpdateContext(target: target, application: application)
        return notificationCenter.addObserver(
            forName: .prismLocaleDidChange,
            object: nil,
            queue: nil
        ) { _ in
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    _ = Self.rebuildMainMenu(
                        target: context.target,
                        application: context.application
                    )
                }
            } else {
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        _ = Self.rebuildMainMenu(
                            target: context.target,
                            application: context.application
                        )
                    }
                }
            }
        }
    }

    /// Constructs the pure native AppKit `NSMenu` presented by the toolbar's `☰` main menu button.
    public static func makeToolbarMainMenu(
        target: AnyObject?,
        canReopenClosedTab: Bool,
        isBookmarksBarVisible: Bool,
        historyEntries: [ImportedHistoryEntry],
        language: PrismLanguage? = nil
    ) -> NSMenu {
        let lang = language ?? BrowserLocalization.shared.currentLanguage
        let l10n: (String) -> String = { PrismL10n.t($0, language: lang) }

        let menu = NSMenu(title: "Prism Main Menu")
        menu.autoenablesItems = false

        // Group 1: Tabs & Windows
        let newTabItem = NSMenuItem(
            title: l10n("menu.toolbar.new_tab"),
            action: #selector(BrowserMenuActions.prismNewTab(_:)),
            keyEquivalent: "t"
        )
        newTabItem.keyEquivalentModifierMask = [.command]
        newTabItem.target = target
        newTabItem.isEnabled = true
        menu.addItem(newTabItem)

        let newWindowItem = NSMenuItem(
            title: l10n("menu.toolbar.new_window"),
            action: #selector(BrowserMenuActions.prismNewWindow(_:)),
            keyEquivalent: "n"
        )
        newWindowItem.keyEquivalentModifierMask = [.command]
        newWindowItem.target = target
        newWindowItem.isEnabled = true
        menu.addItem(newWindowItem)

        let reopenItem = NSMenuItem(
            title: l10n("menu.file.reopen_closed_tab"),
            action: #selector(BrowserMenuActions.prismReopenClosedTab(_:)),
            keyEquivalent: "T"
        )
        reopenItem.keyEquivalentModifierMask = [.command, .shift]
        reopenItem.target = target
        reopenItem.isEnabled = canReopenClosedTab
        menu.addItem(reopenItem)

        menu.addItem(.separator())

        // Group 2: Bookmarks & History Submenus (+ direct quick actions)
        let bookmarksTitle = l10n("menu.bookmarks.title")
        let bookmarksRootItem = NSMenuItem(title: bookmarksTitle, action: nil, keyEquivalent: "")
        let bookmarksSubmenu = NSMenu(title: bookmarksTitle)
        bookmarksSubmenu.autoenablesItems = false

        let bookmarkTabItem = NSMenuItem(
            title: l10n("menu.bookmarks.bookmark_this_tab"),
            action: #selector(BrowserMenuActions.prismBookmarkCurrentPage(_:)),
            keyEquivalent: "d"
        )
        bookmarkTabItem.keyEquivalentModifierMask = [.command]
        bookmarkTabItem.target = target
        bookmarkTabItem.isEnabled = true
        bookmarksSubmenu.addItem(bookmarkTabItem)

        let toggleBarTitle = isBookmarksBarVisible
            ? l10n("menu.bookmarks.hide_bar")
            : l10n("menu.bookmarks.show_bar")

        let submenuToggleBarItem = NSMenuItem(
            title: toggleBarTitle,
            action: #selector(BrowserMenuActions.prismToggleBookmarksBar(_:)),
            keyEquivalent: "B"
        )
        submenuToggleBarItem.keyEquivalentModifierMask = [.command, .shift]
        submenuToggleBarItem.state = isBookmarksBarVisible ? .on : .off
        submenuToggleBarItem.target = target
        submenuToggleBarItem.isEnabled = true
        bookmarksSubmenu.addItem(submenuToggleBarItem)

        bookmarksSubmenu.addItem(.separator())

        let submenuImportBookmarksItem = NSMenuItem(
            title: l10n("menu.bookmarks.import"),
            action: #selector(BrowserMenuActions.prismOpenMigrationSettings(_:)),
            keyEquivalent: ""
        )
        submenuImportBookmarksItem.target = target
        submenuImportBookmarksItem.isEnabled = true
        bookmarksSubmenu.addItem(submenuImportBookmarksItem)

        bookmarksRootItem.submenu = bookmarksSubmenu
        bookmarksRootItem.isEnabled = true
        menu.addItem(bookmarksRootItem)

        let historyTitle = l10n("menu.history.title")
        let historyRootItem = NSMenuItem(title: historyTitle, action: nil, keyEquivalent: "")
        let historySubmenu = NSMenu(title: historyTitle)
        historySubmenu.autoenablesItems = false
        if historyEntries.isEmpty {
            let emptyItem = NSMenuItem(title: l10n("menu.toolbar.no_history"), action: nil, keyEquivalent: "")
            emptyItem.isEnabled = false
            historySubmenu.addItem(emptyItem)
        } else {
            for entry in historyEntries.prefix(15) {
                let displayTitle = entry.title.trimmingCharacters(in: .whitespacesAndNewlines)
                let label = displayTitle.isEmpty ? entry.url : displayTitle
                let item = NSMenuItem(
                    title: String(label.prefix(64)),
                    action: #selector(BrowserMenuActions.prismOpenHistoryURL(_:)),
                    keyEquivalent: ""
                )
                item.representedObject = entry.url
                item.toolTip = entry.url
                item.target = target
                item.isEnabled = true
                historySubmenu.addItem(item)
            }
        }
        historySubmenu.addItem(.separator())
        let importHistoryItem = NSMenuItem(
            title: l10n("menu.toolbar.import_history"),
            action: #selector(BrowserMenuActions.prismOpenMigrationSettings(_:)),
            keyEquivalent: ""
        )
        importHistoryItem.target = target
        importHistoryItem.isEnabled = true
        historySubmenu.addItem(importHistoryItem)

        historyRootItem.submenu = historySubmenu
        historyRootItem.isEnabled = true
        menu.addItem(historyRootItem)

        let bookmarksBarItem = NSMenuItem(
            title: toggleBarTitle,
            action: #selector(BrowserMenuActions.prismToggleBookmarksBar(_:)),
            keyEquivalent: "B"
        )
        bookmarksBarItem.keyEquivalentModifierMask = [.command, .shift]
        bookmarksBarItem.state = isBookmarksBarVisible ? .on : .off
        bookmarksBarItem.target = target
        bookmarksBarItem.isEnabled = true
        menu.addItem(bookmarksBarItem)

        let importItem = NSMenuItem(
            title: l10n("menu.bookmarks.import"),
            action: #selector(BrowserMenuActions.prismOpenMigrationSettings(_:)),
            keyEquivalent: ""
        )
        importItem.target = target
        importItem.isEnabled = true
        menu.addItem(importItem)

        menu.addItem(.separator())

        // Group 3: Zoom & Find
        let zoomTitle = l10n("menu.toolbar.zoom")
        let zoomRootItem = NSMenuItem(title: zoomTitle, action: nil, keyEquivalent: "")
        let zoomSubmenu = NSMenu(title: zoomTitle)
        zoomSubmenu.autoenablesItems = false

        let zoomInItem = NSMenuItem(
            title: l10n("menu.view.zoom_in"),
            action: #selector(BrowserMenuActions.prismZoomIn(_:)),
            keyEquivalent: "+"
        )
        zoomInItem.keyEquivalentModifierMask = [.command]
        zoomInItem.target = target
        zoomInItem.isEnabled = true
        zoomSubmenu.addItem(zoomInItem)

        let zoomOutItem = NSMenuItem(
            title: l10n("menu.view.zoom_out"),
            action: #selector(BrowserMenuActions.prismZoomOut(_:)),
            keyEquivalent: "-"
        )
        zoomOutItem.keyEquivalentModifierMask = [.command]
        zoomOutItem.target = target
        zoomOutItem.isEnabled = true
        zoomSubmenu.addItem(zoomOutItem)

        let resetZoomItem = NSMenuItem(
            title: l10n("menu.view.actual_size"),
            action: #selector(BrowserMenuActions.prismResetZoom(_:)),
            keyEquivalent: "0"
        )
        resetZoomItem.keyEquivalentModifierMask = [.command]
        resetZoomItem.target = target
        resetZoomItem.isEnabled = true
        zoomSubmenu.addItem(resetZoomItem)

        zoomRootItem.submenu = zoomSubmenu
        zoomRootItem.isEnabled = true
        menu.addItem(zoomRootItem)

        let findItem = NSMenuItem(
            title: l10n("menu.toolbar.find_in_page"),
            action: #selector(BrowserMenuActions.prismOpenFindBar(_:)),
            keyEquivalent: "f"
        )
        findItem.keyEquivalentModifierMask = [.command]
        findItem.target = target
        findItem.isEnabled = true
        menu.addItem(findItem)

        menu.addItem(.separator())

        // Group 4: Settings
        let settingsItem = NSMenuItem(
            title: l10n("menu.app.settings"),
            action: #selector(BrowserMenuActions.prismOpenSettings(_:)),
            keyEquivalent: ","
        )
        settingsItem.keyEquivalentModifierMask = [.command]
        settingsItem.target = target
        settingsItem.isEnabled = true
        menu.addItem(settingsItem)

        return menu
    }

    // MARK: - Top Menu Bar Sections

    private static func makeApplicationMenuItem(
        language: PrismLanguage,
        target: AnyObject?
    ) -> NSMenuItem {
        let l10n: (String) -> String = { PrismL10n.t($0, language: language) }
        let item = NSMenuItem(title: "Prism", action: nil, keyEquivalent: "")
        let menu = NSMenu(title: "Prism")

        let settingsItem = NSMenuItem(
            title: l10n("menu.app.settings"),
            action: #selector(BrowserMenuActions.prismOpenSettings(_:)),
            keyEquivalent: ","
        )
        settingsItem.keyEquivalentModifierMask = [.command]
        settingsItem.target = target
        menu.addItem(settingsItem)

        let checkUpdatesItem = NSMenuItem(
            title: l10n("menu.app.check_for_updates"),
            action: #selector(BrowserMenuActions.checkForUpdates(_:)),
            keyEquivalent: ""
        )
        checkUpdatesItem.target = target
        menu.addItem(checkUpdatesItem)

        menu.addItem(.separator())

        let cancelAgentItem = NSMenuItem(
            title: l10n("menu.app.stop_agent"),
            action: #selector(BrowserMenuActions.prismEmergencyCancelAgent(_:)),
            keyEquivalent: "\u{1b}"
        )
        cancelAgentItem.keyEquivalentModifierMask = []
        cancelAgentItem.target = target
        menu.addItem(cancelAgentItem)

        menu.addItem(.separator())

        let hideItem = NSMenuItem(
            title: l10n("menu.app.hide"),
            action: #selector(NSApplication.hide(_:)),
            keyEquivalent: "h"
        )
        menu.addItem(hideItem)

        let hideOthersItem = NSMenuItem(
            title: l10n("menu.app.hide_others"),
            action: #selector(NSApplication.hideOtherApplications(_:)),
            keyEquivalent: "h"
        )
        hideOthersItem.keyEquivalentModifierMask = [.command, .option]
        menu.addItem(hideOthersItem)

        let showAllItem = NSMenuItem(
            title: l10n("menu.app.show_all"),
            action: #selector(NSApplication.unhideAllApplications(_:)),
            keyEquivalent: ""
        )
        menu.addItem(showAllItem)

        menu.addItem(.separator())

        let quitItem = NSMenuItem(
            title: l10n("menu.app.quit"),
            action: #selector(NSApplication.terminate(_:)),
            keyEquivalent: "q"
        )
        menu.addItem(quitItem)

        item.submenu = menu
        return item
    }

    private static func makeFileMenuItem(
        language: PrismLanguage,
        target: AnyObject?
    ) -> NSMenuItem {
        let l10n: (String) -> String = { PrismL10n.t($0, language: language) }
        let title = l10n("menu.file.title")
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        let menu = NSMenu(title: title)

        let newWindowItem = NSMenuItem(
            title: l10n("menu.file.new_window"),
            action: #selector(BrowserMenuActions.prismNewWindow(_:)),
            keyEquivalent: "n"
        )
        newWindowItem.target = target
        menu.addItem(newWindowItem)

        let newIncognitoWindowItem = NSMenuItem(
            title: l10n("menu.file.new_private_window"),
            action: #selector(BrowserMenuActions.prismNewIncognitoWindow(_:)),
            keyEquivalent: "N"
        )
        newIncognitoWindowItem.keyEquivalentModifierMask = [.command, .shift]
        newIncognitoWindowItem.target = target
        menu.addItem(newIncognitoWindowItem)

        let newTabItem = NSMenuItem(
            title: l10n("menu.file.new_tab"),
            action: #selector(BrowserMenuActions.prismNewTab(_:)),
            keyEquivalent: "t"
        )
        newTabItem.target = target
        menu.addItem(newTabItem)

        let reopenClosedTabItem = NSMenuItem(
            title: l10n("menu.file.reopen_closed_tab"),
            action: #selector(BrowserMenuActions.prismReopenClosedTab(_:)),
            keyEquivalent: "T"
        )
        reopenClosedTabItem.keyEquivalentModifierMask = [.command, .shift]
        reopenClosedTabItem.target = target
        menu.addItem(reopenClosedTabItem)

        let focusAddressItem = NSMenuItem(
            title: l10n("menu.file.open_location"),
            action: #selector(BrowserMenuActions.prismFocusAddressBar(_:)),
            keyEquivalent: "l"
        )
        focusAddressItem.target = target
        menu.addItem(focusAddressItem)

        menu.addItem(.separator())

        let closeTabItem = NSMenuItem(
            title: l10n("menu.file.close_tab"),
            action: #selector(BrowserMenuActions.prismCloseTab(_:)),
            keyEquivalent: "w"
        )
        closeTabItem.target = target
        menu.addItem(closeTabItem)

        let savePageAsItem = NSMenuItem(
            title: l10n("menu.file.save_page_as"),
            action: menuActionSelector(for: .savePage),
            keyEquivalent: DeveloperShortcutAction.savePage.keyEquivalent
        )
        savePageAsItem.keyEquivalentModifierMask = DeveloperShortcutAction.savePage.modifierFlags
        savePageAsItem.target = target
        menu.addItem(savePageAsItem)

        menu.addItem(.separator())

        let printItem = NSMenuItem(
            title: l10n("menu.file.print"),
            action: menuActionSelector(for: .printPage),
            keyEquivalent: DeveloperShortcutAction.printPage.keyEquivalent
        )
        printItem.keyEquivalentModifierMask = DeveloperShortcutAction.printPage.modifierFlags
        printItem.target = target
        menu.addItem(printItem)

        item.submenu = menu
        return item
    }

    private static func makeEditMenuItem(
        language: PrismLanguage,
        target: AnyObject?
    ) -> NSMenuItem {
        let l10n: (String) -> String = { PrismL10n.t($0, language: language) }
        let title = l10n("menu.edit.title")
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        let menu = NSMenu(title: title)

        menu.addItem(NSMenuItem(title: l10n("menu.edit.undo"), action: Selector(("undo:")), keyEquivalent: "z"))
        let redoItem = NSMenuItem(title: l10n("menu.edit.redo"), action: Selector(("redo:")), keyEquivalent: "Z")
        redoItem.keyEquivalentModifierMask = [.command, .shift]
        menu.addItem(redoItem)
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: l10n("menu.edit.cut"), action: #selector(NSText.cut(_:)), keyEquivalent: "x"))
        menu.addItem(NSMenuItem(title: l10n("menu.edit.copy"), action: #selector(NSText.copy(_:)), keyEquivalent: "c"))
        menu.addItem(NSMenuItem(title: l10n("menu.edit.paste"), action: #selector(NSText.paste(_:)), keyEquivalent: "v"))
        menu.addItem(NSMenuItem(title: l10n("menu.edit.select_all"), action: #selector(NSText.selectAll(_:)), keyEquivalent: "a"))
        menu.addItem(.separator())

        let findItem = NSMenuItem(
            title: l10n("menu.edit.find"),
            action: #selector(BrowserMenuActions.prismOpenFindBar(_:)),
            keyEquivalent: "f"
        )
        findItem.keyEquivalentModifierMask = [.command]
        findItem.target = target
        menu.addItem(findItem)

        item.submenu = menu
        return item
    }

    private static func makeViewMenuItem(
        language: PrismLanguage,
        target: AnyObject?
    ) -> NSMenuItem {
        let l10n: (String) -> String = { PrismL10n.t($0, language: language) }
        let title = l10n("menu.view.title")
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        let menu = NSMenu(title: title)

        let toggleBookmarksItem = NSMenuItem(
            title: l10n("menu.view.always_show_bookmarks_bar"),
            action: #selector(BrowserMenuActions.prismToggleBookmarksBar(_:)),
            keyEquivalent: "B"
        )
        toggleBookmarksItem.keyEquivalentModifierMask = [.command, .shift]
        toggleBookmarksItem.target = target
        menu.addItem(toggleBookmarksItem)

        let toggleSidePanelItem = NSMenuItem(
            title: l10n("menu.view.toggle_side_panel"),
            action: #selector(BrowserMenuActions.prismToggleSidePanel(_:)),
            keyEquivalent: ""
        )
        toggleSidePanelItem.target = target
        menu.addItem(toggleSidePanelItem)

        menu.addItem(.separator())

        let reloadItem = NSMenuItem(
            title: l10n("menu.view.reload_page"),
            action: #selector(BrowserMenuActions.prismReloadPage(_:)),
            keyEquivalent: "r"
        )
        reloadItem.target = target
        menu.addItem(reloadItem)

        let stopItem = NSMenuItem(
            title: l10n("menu.view.stop_loading"),
            action: #selector(BrowserMenuActions.prismStopLoading(_:)),
            keyEquivalent: "."
        )
        stopItem.keyEquivalentModifierMask = [.command]
        stopItem.target = target
        menu.addItem(stopItem)

        menu.addItem(.separator())

        let actualSizeItem = NSMenuItem(
            title: l10n("menu.view.actual_size"),
            action: #selector(BrowserMenuActions.prismResetZoom(_:)),
            keyEquivalent: "0"
        )
        actualSizeItem.keyEquivalentModifierMask = [.command]
        actualSizeItem.target = target
        menu.addItem(actualSizeItem)

        let zoomInItem = NSMenuItem(
            title: l10n("menu.view.zoom_in"),
            action: #selector(BrowserMenuActions.prismZoomIn(_:)),
            keyEquivalent: "+"
        )
        zoomInItem.keyEquivalentModifierMask = [.command]
        zoomInItem.target = target
        menu.addItem(zoomInItem)

        let zoomOutItem = NSMenuItem(
            title: l10n("menu.view.zoom_out"),
            action: #selector(BrowserMenuActions.prismZoomOut(_:)),
            keyEquivalent: "-"
        )
        zoomOutItem.keyEquivalentModifierMask = [.command]
        zoomOutItem.target = target
        menu.addItem(zoomOutItem)

        menu.addItem(.separator())

        let downloadsItem = NSMenuItem(
            title: l10n("menu.view.downloads"),
            action: #selector(BrowserMenuActions.prismOpenDownloadsPage(_:)),
            keyEquivalent: "l"
        )
        downloadsItem.keyEquivalentModifierMask = [.command, .option]
        downloadsItem.target = target
        menu.addItem(downloadsItem)

        let extensionsItem = NSMenuItem(
            title: l10n("menu.view.extensions"),
            action: #selector(BrowserMenuActions.prismOpenExtensionsSettings(_:)),
            keyEquivalent: ""
        )
        extensionsItem.target = target
        menu.addItem(extensionsItem)

        menu.addItem(.separator())

        let developerTitle = developerSubmenuTitle(for: language)
        let developerRootItem = NSMenuItem(title: developerTitle, action: nil, keyEquivalent: "")
        developerRootItem.submenu = makeDeveloperSubmenu(language: language, target: target)
        menu.addItem(developerRootItem)

        menu.addItem(.separator())

        let fullScreenItem = NSMenuItem(
            title: l10n("menu.view.toggle_full_screen"),
            action: #selector(BrowserMenuActions.prismToggleFullScreen(_:)),
            keyEquivalent: "f"
        )
        fullScreenItem.keyEquivalentModifierMask = [.control, .command]
        fullScreenItem.target = target
        menu.addItem(fullScreenItem)

        item.submenu = menu
        return item
    }

    private static func makeHistoryMenuItem(
        language: PrismLanguage,
        target: AnyObject?
    ) -> NSMenuItem {
        let l10n: (String) -> String = { PrismL10n.t($0, language: language) }
        let title = l10n("menu.history.title")
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        let menu = NSMenu(title: title)

        let backItem = NSMenuItem(
            title: l10n("menu.history.back"),
            action: #selector(BrowserMenuActions.prismGoBack(_:)),
            keyEquivalent: "["
        )
        backItem.target = target
        menu.addItem(backItem)

        let forwardItem = NSMenuItem(
            title: l10n("menu.history.forward"),
            action: #selector(BrowserMenuActions.prismGoForward(_:)),
            keyEquivalent: "]"
        )
        forwardItem.target = target
        menu.addItem(forwardItem)

        menu.addItem(.separator())

        let showHistoryItem = NSMenuItem(
            title: l10n("menu.history.show_full_history"),
            action: #selector(BrowserMenuActions.prismOpenHistoryPage(_:)),
            keyEquivalent: "y"
        )
        showHistoryItem.keyEquivalentModifierMask = [.command]
        showHistoryItem.target = target
        menu.addItem(showHistoryItem)

        let reopenItem = NSMenuItem(
            title: l10n("menu.file.reopen_closed_tab"),
            action: #selector(BrowserMenuActions.prismReopenClosedTab(_:)),
            keyEquivalent: ""
        )
        reopenItem.target = target
        menu.addItem(reopenItem)

        menu.addItem(.separator())

        let clearBrowsingDataItem = NSMenuItem(
            title: l10n("menu.history.clear_browsing_data"),
            action: #selector(BrowserMenuActions.prismOpenClearBrowsingData(_:)),
            keyEquivalent: "\u{08}"
        )
        clearBrowsingDataItem.keyEquivalentModifierMask = [.command, .shift]
        clearBrowsingDataItem.target = target
        menu.addItem(clearBrowsingDataItem)

        item.submenu = menu
        return item
    }

    private static func makeBookmarksMenuItem(
        language: PrismLanguage,
        target: AnyObject?
    ) -> NSMenuItem {
        let l10n: (String) -> String = { PrismL10n.t($0, language: language) }
        let title = l10n("menu.bookmarks.title")
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        let menu = NSMenu(title: title)

        let bookmarkPageItem = NSMenuItem(
            title: l10n("menu.bookmarks.bookmark_this_tab"),
            action: #selector(BrowserMenuActions.prismBookmarkCurrentPage(_:)),
            keyEquivalent: "d"
        )
        bookmarkPageItem.keyEquivalentModifierMask = [.command]
        bookmarkPageItem.target = target
        menu.addItem(bookmarkPageItem)

        let bookmarkManagerItem = NSMenuItem(
            title: l10n("menu.bookmarks.manager"),
            action: #selector(BrowserMenuActions.prismOpenBookmarksManager(_:)),
            keyEquivalent: "b"
        )
        bookmarkManagerItem.keyEquivalentModifierMask = [.command, .option]
        bookmarkManagerItem.target = target
        menu.addItem(bookmarkManagerItem)

        let toggleBarItem = NSMenuItem(
            title: l10n("menu.bookmarks.toggle_bar"),
            action: #selector(BrowserMenuActions.prismToggleBookmarksBar(_:)),
            keyEquivalent: ""
        )
        toggleBarItem.target = target
        menu.addItem(toggleBarItem)

        menu.addItem(.separator())

        let importItem = NSMenuItem(
            title: l10n("menu.bookmarks.import"),
            action: #selector(BrowserMenuActions.prismOpenMigrationSettings(_:)),
            keyEquivalent: ""
        )
        importItem.target = target
        menu.addItem(importItem)

        item.submenu = menu
        return item
    }

    private static func makeWindowMenuItem(
        language: PrismLanguage,
        target: AnyObject?
    ) -> NSMenuItem {
        let l10n: (String) -> String = { PrismL10n.t($0, language: language) }
        let title = l10n("menu.window.title")
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        let menu = NSMenu(title: title)

        menu.addItem(NSMenuItem(title: l10n("menu.window.minimize"), action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m"))
        menu.addItem(NSMenuItem(title: l10n("menu.window.zoom"), action: #selector(NSWindow.performZoom(_:)), keyEquivalent: ""))
        menu.addItem(.separator())

        let nextTabItem = NSMenuItem(
            title: l10n("menu.window.next_tab"),
            action: #selector(BrowserMenuActions.prismSelectNextTab(_:)),
            keyEquivalent: "\t"
        )
        nextTabItem.keyEquivalentModifierMask = [.control]
        nextTabItem.target = target
        menu.addItem(nextTabItem)

        let prevTabItem = NSMenuItem(
            title: l10n("menu.window.previous_tab"),
            action: #selector(BrowserMenuActions.prismSelectPreviousTab(_:)),
            keyEquivalent: "\t"
        )
        prevTabItem.keyEquivalentModifierMask = [.control, .shift]
        prevTabItem.target = target
        menu.addItem(prevTabItem)

        menu.addItem(.separator())

        for index in 1...9 {
            let label = index == 9
                ? l10n("menu.window.select_last_tab")
                : PrismL10n.t("menu.window.select_tab", language: language, replacing: ["index": "\(index)"])
            let tabItem = NSMenuItem(
                title: label,
                action: #selector(BrowserMenuActions.prismSelectTabByShortcut(_:)),
                keyEquivalent: "\(index)"
            )
            tabItem.tag = index
            tabItem.target = target
            menu.addItem(tabItem)
        }

        item.submenu = menu
        return item
    }
}
