import AppKit

/// Standard macOS Responder Chain action selectors implemented by BrowserWindowController and AppDelegate.
@MainActor
@objc public protocol BrowserMenuActions: AnyObject {
    @objc optional func prismNewWindow(_ sender: Any?)
    @objc optional func prismNewTab(_ sender: Any?)
    @objc optional func prismCloseTab(_ sender: Any?)
    @objc optional func prismFocusAddressBar(_ sender: Any?)
    @objc optional func prismReloadPage(_ sender: Any?)
    @objc optional func prismGoBack(_ sender: Any?)
    @objc optional func prismGoForward(_ sender: Any?)
    @objc optional func prismSelectTabByShortcut(_ sender: Any?)
    @objc optional func prismOpenSettings(_ sender: Any?)
    @objc optional func prismEmergencyCancelAgent(_ sender: Any?)
}

/// Constructs the native macOS menu bar with standard browser keyboard shortcuts.
@MainActor
public enum BrowserMenuBuilder {
    public static func makeMainMenu() -> NSMenu {
        let mainMenu = NSMenu(title: "MainMenu")

        mainMenu.addItem(makeApplicationMenuItem())
        mainMenu.addItem(makeFileMenuItem())
        mainMenu.addItem(makeEditMenuItem())
        mainMenu.addItem(makeViewMenuItem())
        mainMenu.addItem(makeHistoryMenuItem())
        mainMenu.addItem(makeWindowMenuItem())

        return mainMenu
    }

    private static func makeApplicationMenuItem() -> NSMenuItem {
        let item = NSMenuItem()
        let menu = NSMenu(title: "Prism")

        let settingsItem = NSMenuItem(
            title: "Settings…",
            action: #selector(BrowserMenuActions.prismOpenSettings(_:)),
            keyEquivalent: ","
        )
        settingsItem.keyEquivalentModifierMask = [.command]
        menu.addItem(settingsItem)

        menu.addItem(.separator())

        let cancelAgentItem = NSMenuItem(
            title: "Emergency Stop Active AI Agent",
            action: #selector(BrowserMenuActions.prismEmergencyCancelAgent(_:)),
            keyEquivalent: "\u{1b}"
        )
        cancelAgentItem.keyEquivalentModifierMask = []
        menu.addItem(cancelAgentItem)

        menu.addItem(.separator())

        let hideItem = NSMenuItem(
            title: "Hide Prism",
            action: #selector(NSApplication.hide(_:)),
            keyEquivalent: "h"
        )
        menu.addItem(hideItem)

        let hideOthersItem = NSMenuItem(
            title: "Hide Others",
            action: #selector(NSApplication.hideOtherApplications(_:)),
            keyEquivalent: "h"
        )
        hideOthersItem.keyEquivalentModifierMask = [.command, .option]
        menu.addItem(hideOthersItem)

        let showAllItem = NSMenuItem(
            title: "Show All",
            action: #selector(NSApplication.unhideAllApplications(_:)),
            keyEquivalent: ""
        )
        menu.addItem(showAllItem)

        menu.addItem(.separator())

        let quitItem = NSMenuItem(
            title: "Quit Prism",
            action: #selector(NSApplication.terminate(_:)),
            keyEquivalent: "q"
        )
        menu.addItem(quitItem)

        item.submenu = menu
        return item
    }

    private static func makeFileMenuItem() -> NSMenuItem {
        let item = NSMenuItem()
        let menu = NSMenu(title: "File")

        let newWindowItem = NSMenuItem(
            title: "New Window",
            action: #selector(BrowserMenuActions.prismNewWindow(_:)),
            keyEquivalent: "n"
        )
        menu.addItem(newWindowItem)

        let newTabItem = NSMenuItem(
            title: "New Tab",
            action: #selector(BrowserMenuActions.prismNewTab(_:)),
            keyEquivalent: "t"
        )
        menu.addItem(newTabItem)

        let focusAddressItem = NSMenuItem(
            title: "Open Location…",
            action: #selector(BrowserMenuActions.prismFocusAddressBar(_:)),
            keyEquivalent: "l"
        )
        menu.addItem(focusAddressItem)

        menu.addItem(.separator())

        let closeTabItem = NSMenuItem(
            title: "Close Tab",
            action: #selector(BrowserMenuActions.prismCloseTab(_:)),
            keyEquivalent: "w"
        )
        menu.addItem(closeTabItem)

        item.submenu = menu
        return item
    }

    private static func makeEditMenuItem() -> NSMenuItem {
        let item = NSMenuItem()
        let menu = NSMenu(title: "Edit")

        menu.addItem(NSMenuItem(title: "Undo", action: Selector(("undo:")), keyEquivalent: "z"))
        let redoItem = NSMenuItem(title: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        redoItem.keyEquivalentModifierMask = [.command, .shift]
        menu.addItem(redoItem)
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x"))
        menu.addItem(NSMenuItem(title: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c"))
        menu.addItem(NSMenuItem(title: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v"))
        menu.addItem(NSMenuItem(title: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a"))

        item.submenu = menu
        return item
    }

    private static func makeViewMenuItem() -> NSMenuItem {
        let item = NSMenuItem()
        let menu = NSMenu(title: "View")

        let reloadItem = NSMenuItem(
            title: "Reload Page",
            action: #selector(BrowserMenuActions.prismReloadPage(_:)),
            keyEquivalent: "r"
        )
        menu.addItem(reloadItem)

        item.submenu = menu
        return item
    }

    private static func makeHistoryMenuItem() -> NSMenuItem {
        let item = NSMenuItem()
        let menu = NSMenu(title: "History")

        let backItem = NSMenuItem(
            title: "Back",
            action: #selector(BrowserMenuActions.prismGoBack(_:)),
            keyEquivalent: "["
        )
        menu.addItem(backItem)

        let forwardItem = NSMenuItem(
            title: "Forward",
            action: #selector(BrowserMenuActions.prismGoForward(_:)),
            keyEquivalent: "]"
        )
        menu.addItem(forwardItem)

        item.submenu = menu
        return item
    }

    private static func makeWindowMenuItem() -> NSMenuItem {
        let item = NSMenuItem()
        let menu = NSMenu(title: "Window")

        menu.addItem(NSMenuItem(title: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m"))
        menu.addItem(NSMenuItem(title: "Zoom", action: #selector(NSWindow.performZoom(_:)), keyEquivalent: ""))
        menu.addItem(.separator())

        for index in 1...9 {
            let label = index == 9 ? "Select Last Tab" : "Select Tab \(index)"
            let tabItem = NSMenuItem(
                title: label,
                action: #selector(BrowserMenuActions.prismSelectTabByShortcut(_:)),
                keyEquivalent: "\(index)"
            )
            tabItem.tag = index
            menu.addItem(tabItem)
        }

        item.submenu = menu
        return item
    }
}
