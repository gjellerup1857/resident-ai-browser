import AppKit
import Foundation

// ============================================================================
// Project Prism for macOS — Brave-Style Page Context Menu Controller
// ============================================================================
// Pure native AppKit `NSMenu` builder & presenter replicating Brave's page
// right-click context menu with four-language localization (zh-TW / zh-CN /
// en / ja), automatic context adaptation (Page, Link, Image, Text Selection,
// Editable Input), dynamic Chrome Extension submenus with 16×16 PNG icons
// (e.g. Bitwarden), and right-click `(x, y)` coordinate forwarding for
// DevTools Inspect Element.

// MARK: - Extension Context Menu Data Model

/// Recursive descriptor for a Chrome Extension context menu item bridged from CEF `CefMenuModel`.
public struct PrismExtensionContextMenuItem: Sendable, Equatable, Hashable, Codable {
    public let commandID: Int32
    public let title: String
    public let extensionID: String?
    public let iconPath: String?
    public let isEnabled: Bool
    public let isSeparator: Bool
    public let children: [PrismExtensionContextMenuItem]

    public init(
        commandID: Int32,
        title: String,
        extensionID: String? = nil,
        iconPath: String? = nil,
        isEnabled: Bool = true,
        isSeparator: Bool = false,
        children: [PrismExtensionContextMenuItem] = []
    ) {
        self.commandID = commandID
        self.title = title
        self.extensionID = extensionID
        self.iconPath = iconPath
        self.isEnabled = isEnabled
        self.isSeparator = isSeparator
        self.children = children
    }

    private enum CodingKeys: String, CodingKey {
        case commandID
        case command_id
        case title
        case label
        case extensionID
        case extension_id
        case iconPath
        case icon_path
        case isEnabled
        case enabled
        case isSeparator
        case is_separator
        case children
        case submenu
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.commandID = try container.decodeIfPresent(Int32.self, forKey: .commandID)
            ?? container.decodeIfPresent(Int32.self, forKey: .command_id)
            ?? 0
        self.title = try container.decodeIfPresent(String.self, forKey: .title)
            ?? container.decodeIfPresent(String.self, forKey: .label)
            ?? ""
        self.extensionID = try container.decodeIfPresent(String.self, forKey: .extensionID)
            ?? container.decodeIfPresent(String.self, forKey: .extension_id)
        self.iconPath = try container.decodeIfPresent(String.self, forKey: .iconPath)
            ?? container.decodeIfPresent(String.self, forKey: .icon_path)
        self.isEnabled = try container.decodeIfPresent(Bool.self, forKey: .isEnabled)
            ?? container.decodeIfPresent(Bool.self, forKey: .enabled)
            ?? true
        self.isSeparator = try container.decodeIfPresent(Bool.self, forKey: .isSeparator)
            ?? container.decodeIfPresent(Bool.self, forKey: .is_separator)
            ?? false
        self.children = try container.decodeIfPresent([PrismExtensionContextMenuItem].self, forKey: .children)
            ?? container.decodeIfPresent([PrismExtensionContextMenuItem].self, forKey: .submenu)
            ?? []
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(commandID, forKey: .commandID)
        try container.encode(title, forKey: .title)
        try container.encodeIfPresent(extensionID, forKey: .extensionID)
        try container.encodeIfPresent(iconPath, forKey: .iconPath)
        try container.encode(isEnabled, forKey: .isEnabled)
        try container.encode(isSeparator, forKey: .isSeparator)
        try container.encode(children, forKey: .children)
    }

    /// Decodes a JSON array produced by `CefBridge` (`RunContextMenu` extension item snapshot).
    /// Accepts both snake_case (`command_id`, `label`, `submenu`) and camelCase keys.
    public static func decodeJSON(_ jsonString: String) -> [PrismExtensionContextMenuItem] {
        let trimmed = jsonString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let data = trimmed.data(using: .utf8) else {
            return []
        }
        return (try? JSONDecoder().decode([PrismExtensionContextMenuItem].self, from: data)) ?? []
    }
}

// MARK: - Pure Data Input Request Model

/// Pure value-type input describing the exact web page hit-test state at a right-click location.
public struct PrismPageContextMenuRequest: Sendable, Equatable {
    public let pointInView: CGPoint
    public let pageURL: String
    public let pageTitle: String
    public let linkURL: String?
    public let mediaSourceURL: String?
    public let selectionText: String?
    public let isEditable: Bool
    public let canGoBack: Bool
    public let canGoForward: Bool
    public let extensionItems: [PrismExtensionContextMenuItem]
    public let searchEngineName: String?

    public init(
        pointInView: CGPoint,
        pageURL: String,
        pageTitle: String = "",
        linkURL: String? = nil,
        mediaSourceURL: String? = nil,
        selectionText: String? = nil,
        isEditable: Bool = false,
        canGoBack: Bool = false,
        canGoForward: Bool = false,
        extensionItems: [PrismExtensionContextMenuItem] = [],
        searchEngineName: String? = nil
    ) {
        self.pointInView = pointInView
        self.pageURL = pageURL
        self.pageTitle = pageTitle
        self.linkURL = linkURL
        self.mediaSourceURL = mediaSourceURL
        self.selectionText = selectionText
        self.isEditable = isEditable
        self.canGoBack = canGoBack
        self.canGoForward = canGoForward
        self.extensionItems = extensionItems
        self.searchEngineName = searchEngineName
    }
}

// MARK: - Context Kind & Stable Identifiers

/// Primary context classification derived from a `PrismPageContextMenuRequest`.
public enum PrismPageContextMenuKind: String, Sendable, Equatable, CaseIterable {
    case editable
    case link
    case image
    case selection
    case page
}

/// Stable `NSUserInterfaceItemIdentifier` keys assigned to each native `NSMenuItem`.
public enum PrismPageContextMenuItemIdentifier: String, Sendable, Equatable, CaseIterable {
    // Standard page actions
    case back = "prism.ctx.back"
    case forward = "prism.ctx.forward"
    case reload = "prism.ctx.reload"
    case savePageAs = "prism.ctx.savePageAs"
    case print = "prism.ctx.print"
    case copyPageLink = "prism.ctx.copyPageLink"
    case createQRCode = "prism.ctx.createQRCode"
    case translatePage = "prism.ctx.translatePage"
    case viewPageSource = "prism.ctx.viewPageSource"
    case inspectElement = "prism.ctx.inspectElement"

    // Link actions
    case openLinkInNewTab = "prism.ctx.openLinkInNewTab"
    case openLinkInNewWindow = "prism.ctx.openLinkInNewWindow"
    case openLinkInPrivateWindow = "prism.ctx.openLinkInPrivateWindow"
    case copyLinkAddress = "prism.ctx.copyLinkAddress"

    // Image / media actions
    case openImageInNewTab = "prism.ctx.openImageInNewTab"
    case saveImageAs = "prism.ctx.saveImageAs"
    case copyImageAddress = "prism.ctx.copyImageAddress"

    // Selection actions
    case copySelection = "prism.ctx.copySelection"
    case searchSelection = "prism.ctx.searchSelection"
    case askOraAI = "prism.ctx.askOraAI"

    // Editable input actions
    case undo = "prism.ctx.undo"
    case redo = "prism.ctx.redo"
    case cut = "prism.ctx.cut"
    case copy = "prism.ctx.copy"
    case paste = "prism.ctx.paste"
    case selectAll = "prism.ctx.selectAll"

    public var itemIdentifier: NSUserInterfaceItemIdentifier {
        NSUserInterfaceItemIdentifier(rawValue)
    }

    public static func extensionItemIdentifier(commandID: Int32) -> NSUserInterfaceItemIdentifier {
        NSUserInterfaceItemIdentifier("prism.ctx.extension.\(commandID)")
    }
}

// MARK: - Action Routing Callbacks

/// Decoupled `@MainActor` action callbacks wired by `BrowserWindowController` or tests.
@MainActor
public struct PrismPageContextMenuActions {
    // Page navigation & tools
    public var onGoBack: (@MainActor () -> Void)?
    public var onGoForward: (@MainActor () -> Void)?
    public var onReload: (@MainActor () -> Void)?
    public var onSavePageAs: (@MainActor () -> Void)?
    public var onPrint: (@MainActor () -> Void)?
    public var onCopyPageLink: (@MainActor (String) -> Void)?
    public var onCreateQRCode: (@MainActor (String, String) -> Void)?
    public var onTranslatePage: (@MainActor (String, PrismLanguage) -> Void)?
    public var onViewPageSource: (@MainActor (String) -> Void)?
    public var onInspectElement: (@MainActor (CGPoint) -> Void)?

    // Chrome extension commands
    public var onExecuteExtensionCommand: (@MainActor (Int32) -> Void)?

    // Link context
    public var onOpenLinkInNewTab: (@MainActor (String) -> Void)?
    public var onOpenLinkInNewWindow: (@MainActor (String) -> Void)?
    public var onOpenLinkInPrivateWindow: (@MainActor (String) -> Void)?
    public var onCopyLinkAddress: (@MainActor (String) -> Void)?

    // Image context
    public var onOpenImageInNewTab: (@MainActor (String) -> Void)?
    public var onSaveImageAs: (@MainActor (String) -> Void)?
    public var onCopyImageAddress: (@MainActor (String) -> Void)?

    // Selection context
    public var onCopySelection: (@MainActor (String) -> Void)?
    public var onSearchSelection: (@MainActor (String) -> Void)?
    public var onAskOraAI: (@MainActor (String) -> Void)?

    // Editable input context
    public var onUndo: (@MainActor () -> Void)?
    public var onRedo: (@MainActor () -> Void)?
    public var onCut: (@MainActor () -> Void)?
    public var onCopy: (@MainActor () -> Void)?
    public var onPaste: (@MainActor () -> Void)?
    public var onSelectAll: (@MainActor () -> Void)?

    // Dismiss without selecting any command (allows releasing pending CEF context menu callbacks)
    public var onMenuDidCloseWithoutCommand: (@MainActor () -> Void)?

    public init(
        onGoBack: (@MainActor () -> Void)? = nil,
        onGoForward: (@MainActor () -> Void)? = nil,
        onReload: (@MainActor () -> Void)? = nil,
        onSavePageAs: (@MainActor () -> Void)? = nil,
        onPrint: (@MainActor () -> Void)? = nil,
        onCopyPageLink: (@MainActor (String) -> Void)? = nil,
        onCreateQRCode: (@MainActor (String, String) -> Void)? = nil,
        onTranslatePage: (@MainActor (String, PrismLanguage) -> Void)? = nil,
        onViewPageSource: (@MainActor (String) -> Void)? = nil,
        onInspectElement: (@MainActor (CGPoint) -> Void)? = nil,
        onExecuteExtensionCommand: (@MainActor (Int32) -> Void)? = nil,
        onOpenLinkInNewTab: (@MainActor (String) -> Void)? = nil,
        onOpenLinkInNewWindow: (@MainActor (String) -> Void)? = nil,
        onOpenLinkInPrivateWindow: (@MainActor (String) -> Void)? = nil,
        onCopyLinkAddress: (@MainActor (String) -> Void)? = nil,
        onOpenImageInNewTab: (@MainActor (String) -> Void)? = nil,
        onSaveImageAs: (@MainActor (String) -> Void)? = nil,
        onCopyImageAddress: (@MainActor (String) -> Void)? = nil,
        onCopySelection: (@MainActor (String) -> Void)? = nil,
        onSearchSelection: (@MainActor (String) -> Void)? = nil,
        onAskOraAI: (@MainActor (String) -> Void)? = nil,
        onUndo: (@MainActor () -> Void)? = nil,
        onRedo: (@MainActor () -> Void)? = nil,
        onCut: (@MainActor () -> Void)? = nil,
        onCopy: (@MainActor () -> Void)? = nil,
        onPaste: (@MainActor () -> Void)? = nil,
        onSelectAll: (@MainActor () -> Void)? = nil,
        onMenuDidCloseWithoutCommand: (@MainActor () -> Void)? = nil
    ) {
        self.onGoBack = onGoBack
        self.onGoForward = onGoForward
        self.onReload = onReload
        self.onSavePageAs = onSavePageAs
        self.onPrint = onPrint
        self.onCopyPageLink = onCopyPageLink
        self.onCreateQRCode = onCreateQRCode
        self.onTranslatePage = onTranslatePage
        self.onViewPageSource = onViewPageSource
        self.onInspectElement = onInspectElement
        self.onExecuteExtensionCommand = onExecuteExtensionCommand
        self.onOpenLinkInNewTab = onOpenLinkInNewTab
        self.onOpenLinkInNewWindow = onOpenLinkInNewWindow
        self.onOpenLinkInPrivateWindow = onOpenLinkInPrivateWindow
        self.onCopyLinkAddress = onCopyLinkAddress
        self.onOpenImageInNewTab = onOpenImageInNewTab
        self.onSaveImageAs = onSaveImageAs
        self.onCopyImageAddress = onCopyImageAddress
        self.onCopySelection = onCopySelection
        self.onSearchSelection = onSearchSelection
        self.onAskOraAI = onAskOraAI
        self.onUndo = onUndo
        self.onRedo = onRedo
        self.onCut = onCut
        self.onCopy = onCopy
        self.onPaste = onPaste
        self.onSelectAll = onSelectAll
        self.onMenuDidCloseWithoutCommand = onMenuDidCloseWithoutCommand
    }
}

// MARK: - Internal Action Trampoline

/// Retained inside each `NSMenuItem.representedObject` so every built `NSMenu` remains
/// self-contained and leak-free when released by AppKit.
@MainActor
private final class ContextMenuActionTrampoline: NSObject {
    let commandID: Int32?
    private let handler: @MainActor () -> Void

    init(commandID: Int32? = nil, handler: @escaping @MainActor () -> Void) {
        self.commandID = commandID
        self.handler = handler
        super.init()
    }

    @objc func invoke(_ sender: Any?) {
        handler()
    }
}

// MARK: - Four-Language Localization Table

private enum PageContextMenuStrings {
    static func back(_ lang: PrismLanguage) -> String {
        switch lang {
        case .zhHant: return "上一頁"
        case .zhHans: return "返回"
        case .english: return "Back"
        case .japanese: return "戻る"
        }
    }

    static func forward(_ lang: PrismLanguage) -> String {
        switch lang {
        case .zhHant: return "下一頁"
        case .zhHans: return "前进"
        case .english: return "Forward"
        case .japanese: return "進む"
        }
    }

    static func reload(_ lang: PrismLanguage) -> String {
        switch lang {
        case .zhHant: return "重新載入"
        case .zhHans: return "重新加载"
        case .english: return "Reload"
        case .japanese: return "再読み込み"
        }
    }

    static func saveAs(_ lang: PrismLanguage) -> String {
        switch lang {
        case .zhHant: return "另存為…"
        case .zhHans: return "另存为…"
        case .english: return "Save As…"
        case .japanese: return "名前を付けて保存…"
        }
    }

    static func print(_ lang: PrismLanguage) -> String {
        switch lang {
        case .zhHant: return "列印…"
        case .zhHans: return "打印…"
        case .english: return "Print…"
        case .japanese: return "印刷…"
        }
    }

    static func copyPageLink(_ lang: PrismLanguage) -> String {
        switch lang {
        case .zhHant: return "複製頁面連結"
        case .zhHans: return "复制页面链接"
        case .english: return "Copy Page Link"
        case .japanese: return "ページのリンクをコピー"
        }
    }

    static func createQRCode(_ lang: PrismLanguage) -> String {
        switch lang {
        case .zhHant: return "為這個頁面建立 QR 圖碼"
        case .zhHans: return "为此页面创建二维码"
        case .english: return "Create QR Code for This Page"
        case .japanese: return "このページの QR コードを作成"
        }
    }

    static func translateToCurrentLanguage(_ lang: PrismLanguage) -> String {
        switch lang {
        case .zhHant: return "翻譯成中文（繁體）"
        case .zhHans: return "翻译成中文（简体）"
        case .english: return "Translate to English"
        case .japanese: return "日本語に翻訳"
        }
    }

    static func viewPageSource(_ lang: PrismLanguage) -> String {
        switch lang {
        case .zhHant: return "檢視網頁原始碼"
        case .zhHans: return "查看网页源代码"
        case .english: return "View Page Source"
        case .japanese: return "ページのソースを表示"
        }
    }

    static func inspect(_ lang: PrismLanguage) -> String {
        switch lang {
        case .zhHant: return "檢查"
        case .zhHans: return "检查"
        case .english: return "Inspect"
        case .japanese: return "検証"
        }
    }

    // Link context
    static func openLinkInNewTab(_ lang: PrismLanguage) -> String {
        switch lang {
        case .zhHant: return "在新分頁開啟連結"
        case .zhHans: return "在新标签页中打开链接"
        case .english: return "Open Link in New Tab"
        case .japanese: return "新しいタブでリンクを開く"
        }
    }

    static func openLinkInNewWindow(_ lang: PrismLanguage) -> String {
        switch lang {
        case .zhHant: return "在新視窗開啟"
        case .zhHans: return "在新窗口中打开"
        case .english: return "Open Link in New Window"
        case .japanese: return "新しいウインドウで開く"
        }
    }

    static func openLinkInPrivateWindow(_ lang: PrismLanguage) -> String {
        switch lang {
        case .zhHant: return "在無痕視窗開啟"
        case .zhHans: return "在无痕窗口中打开"
        case .english: return "Open Link in Private Window"
        case .japanese: return "プライベートウインドウで開く"
        }
    }

    static func copyLinkAddress(_ lang: PrismLanguage) -> String {
        switch lang {
        case .zhHant: return "複製連結網址"
        case .zhHans: return "复制链接地址"
        case .english: return "Copy Link Address"
        case .japanese: return "リンクのアドレスをコピー"
        }
    }

    // Image context
    static func openImageInNewTab(_ lang: PrismLanguage) -> String {
        switch lang {
        case .zhHant: return "在新分頁開啟圖片"
        case .zhHans: return "在新标签页中打开图片"
        case .english: return "Open Image in New Tab"
        case .japanese: return "新しいタブで画像を開く"
        }
    }

    static func saveImageAs(_ lang: PrismLanguage) -> String {
        switch lang {
        case .zhHant: return "另存圖片…"
        case .zhHans: return "图片另存为…"
        case .english: return "Save Image As…"
        case .japanese: return "名前を付けて画像を保存…"
        }
    }

    static func copyImageAddress(_ lang: PrismLanguage) -> String {
        switch lang {
        case .zhHant: return "複製圖片網址"
        case .zhHans: return "复制图片地址"
        case .english: return "Copy Image Address"
        case .japanese: return "画像アドレスをコピー"
        }
    }

    // Selection context
    static func copy(_ lang: PrismLanguage) -> String {
        switch lang {
        case .zhHant: return "複製"
        case .zhHans: return "复制"
        case .english: return "Copy"
        case .japanese: return "コピー"
        }
    }

    static func searchSelection(engineName: String, snippet: String, language lang: PrismLanguage) -> String {
        switch lang {
        case .zhHant: return "以 \(engineName) 搜尋「\(snippet)」"
        case .zhHans: return "使用 \(engineName) 搜索“\(snippet)”"
        case .english: return "Search \(engineName) for “\(snippet)”"
        case .japanese: return "\(engineName) で「\(snippet)」を検索"
        }
    }

    static func askOraAI(_ lang: PrismLanguage) -> String {
        switch lang {
        case .zhHant: return "詢問 Ora AI"
        case .zhHans: return "询问 Ora AI"
        case .english: return "Ask Ora AI"
        case .japanese: return "Ora AI に質問"
        }
    }

    // Editable input context
    static func undo(_ lang: PrismLanguage) -> String {
        switch lang {
        case .zhHant: return "復原"
        case .zhHans: return "撤销"
        case .english: return "Undo"
        case .japanese: return "取り消す"
        }
    }

    static func redo(_ lang: PrismLanguage) -> String {
        switch lang {
        case .zhHant: return "重做"
        case .zhHans: return "重做"
        case .english: return "Redo"
        case .japanese: return "やり直す"
        }
    }

    static func cut(_ lang: PrismLanguage) -> String {
        switch lang {
        case .zhHant: return "剪下"
        case .zhHans: return "剪切"
        case .english: return "Cut"
        case .japanese: return "カット"
        }
    }

    static func paste(_ lang: PrismLanguage) -> String {
        switch lang {
        case .zhHant: return "貼上"
        case .zhHans: return "粘贴"
        case .english: return "Paste"
        case .japanese: return "ペースト"
        }
    }

    static func selectAll(_ lang: PrismLanguage) -> String {
        switch lang {
        case .zhHant: return "全選"
        case .zhHans: return "全选"
        case .english: return "Select All"
        case .japanese: return "すべてを選択"
        }
    }
}

// MARK: - Brave Page Context Menu Controller

/// Builds and presents a native macOS `NSMenu` replicating Brave's page context menu
/// with automatic context switching, dynamic Chrome extension submenus, and DevTools Inspect routing.
@MainActor
public final class BravePageContextMenuController: NSObject {
    /// Standard 16×16 pt icon size for injected Chrome extension menu items.
    public static let extensionIconSize = NSSize(width: 16, height: 16)
    /// Maximum character length shown inside `Search <Engine> for “…”` menu labels.
    public static let maxSelectionPreviewLength = 32
    /// Guard depth for nested extension submenus to prevent pathological recursion.
    public static let maxExtensionSubmenuDepth = 8
    /// Maximum local extension icon file size (4 MiB) read from disk.
    private static let maxIconFileBytes: UInt64 = 4 * 1024 * 1024

    private let languageProvider: @MainActor () -> PrismLanguage
    private let searchEngineNameProvider: @MainActor () -> String
    private let extensionIconPathResolver: @MainActor (String?, String) -> String?

    public init(
        languageProvider: @escaping @MainActor () -> PrismLanguage = { PrismL10n.currentLanguage },
        searchEngineNameProvider: @escaping @MainActor () -> String = { SearchEnginePreference.load().displayName },
        extensionIconPathResolver: (@MainActor (String?, String) -> String?)? = nil
    ) {
        self.languageProvider = languageProvider
        self.searchEngineNameProvider = searchEngineNameProvider
        self.extensionIconPathResolver = extensionIconPathResolver ?? Self.defaultExtensionIconPathResolver
        super.init()
    }

    // MARK: - Context Classification

    /// Classifies the primary menu layout for a hit-test request.
    public static func classifyContext(for request: PrismPageContextMenuRequest) -> PrismPageContextMenuKind {
        if request.isEditable {
            return .editable
        }
        if normalizedNonEmpty(request.linkURL) != nil {
            return .link
        }
        if normalizedNonEmpty(request.mediaSourceURL) != nil {
            return .image
        }
        if normalizedNonEmpty(request.selectionText) != nil {
            return .selection
        }
        return .page
    }

    /// Formats selected text for display in the `Search <Engine> for “…”` menu item.
    public static func selectionPreviewSnippet(
        from rawSelection: String,
        maxLength: Int = BravePageContextMenuController.maxSelectionPreviewLength
    ) -> String {
        let collapsed = rawSelection
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        guard collapsed.count > maxLength, maxLength > 1 else {
            return collapsed
        }
        let endIndex = collapsed.index(collapsed.startIndex, offsetBy: maxLength)
        return String(collapsed[..<endIndex]).trimmingCharacters(in: .whitespaces) + "…"
    }

    // MARK: - Menu Construction

    /// Builds a complete native `NSMenu` for `request`, dynamically adapting to
    /// editable inputs, links, images, text selections, or standard pages, and injecting
    /// Chrome extension items/submenus with real 16×16 PNG icons.
    public func buildMenu(
        for request: PrismPageContextMenuRequest,
        actions: PrismPageContextMenuActions,
        language: PrismLanguage? = nil
    ) -> NSMenu {
        let didInvokeCommand = CommandInvocationFlag()
        return buildMenuInternal(
            for: request,
            actions: actions,
            language: language ?? languageProvider(),
            didInvokeCommand: didInvokeCommand
        )
    }

    /// Presents the built context menu at `point` (defaulting to `request.pointInView`) inside `view`.
    /// When the user dismisses the menu without triggering any command, `actions.onMenuDidCloseWithoutCommand`
    /// is invoked so pending CEF `CefRunContextMenuCallback` handles are cleanly cancelled.
    @discardableResult
    public func present(
        for request: PrismPageContextMenuRequest,
        in view: NSView,
        at point: NSPoint? = nil,
        actions: PrismPageContextMenuActions,
        language: PrismLanguage? = nil
    ) -> NSMenu {
        let didInvokeCommand = CommandInvocationFlag()
        let menu = buildMenuInternal(
            for: request,
            actions: actions,
            language: language ?? languageProvider(),
            didInvokeCommand: didInvokeCommand
        )
        let targetPoint = point ?? NSPoint(x: request.pointInView.x, y: request.pointInView.y)
        let selected = menu.popUp(positioning: nil, at: targetPoint, in: view)
        if !selected && !didInvokeCommand.wasInvoked {
            actions.onMenuDidCloseWithoutCommand?()
        }
        return menu
    }

    /// Deterministically invokes an `NSMenuItem` created by `buildMenu(for:actions:language:)`.
    /// Returns `true` if the item was enabled and had an executable action.
    @discardableResult
    public func triggerItem(_ item: NSMenuItem) -> Bool {
        guard item.isEnabled,
              !item.isSeparatorItem,
              let trampoline = item.representedObject as? ContextMenuActionTrampoline
        else {
            return false
        }
        trampoline.invoke(item)
        return true
    }

    // MARK: - Internal Builder

    private final class CommandInvocationFlag {
        var wasInvoked = false
    }

    private func buildMenuInternal(
        for request: PrismPageContextMenuRequest,
        actions: PrismPageContextMenuActions,
        language: PrismLanguage,
        didInvokeCommand: CommandInvocationFlag
    ) -> NSMenu {
        let menu = NSMenu(title: request.pageTitle)
        menu.autoenablesItems = false

        let kind = Self.classifyContext(for: request)
        let linkURL = Self.normalizedNonEmpty(request.linkURL)
        let mediaURL = Self.normalizedNonEmpty(request.mediaSourceURL)
        let selection = Self.normalizedNonEmpty(request.selectionText)
        let searchEngine = Self.normalizedNonEmpty(request.searchEngineName) ?? searchEngineNameProvider()

        switch kind {
        case .editable:
            appendEditableSection(to: menu, actions: actions, language: language, flag: didInvokeCommand)
            if let selection {
                menu.addItem(.separator())
                appendSelectionSearchAndAISection(
                    to: menu,
                    selection: selection,
                    searchEngine: searchEngine,
                    actions: actions,
                    language: language,
                    flag: didInvokeCommand
                )
            }
            appendExtensionsSectionIfPresent(
                to: menu,
                items: request.extensionItems,
                actions: actions,
                flag: didInvokeCommand,
                addLeadingSeparator: true
            )
            menu.addItem(.separator())
            appendInspectItem(to: menu, point: request.pointInView, actions: actions, language: language, flag: didInvokeCommand)

        case .link:
            if let linkURL {
                appendLinkSection(to: menu, linkURL: linkURL, actions: actions, language: language, flag: didInvokeCommand)
            }
            if let mediaURL {
                menu.addItem(.separator())
                appendImageSection(to: menu, imageURL: mediaURL, actions: actions, language: language, flag: didInvokeCommand)
            }
            if let selection {
                menu.addItem(.separator())
                appendSelectionSection(
                    to: menu,
                    selection: selection,
                    searchEngine: searchEngine,
                    actions: actions,
                    language: language,
                    flag: didInvokeCommand
                )
            }
            appendExtensionsSectionIfPresent(
                to: menu,
                items: request.extensionItems,
                actions: actions,
                flag: didInvokeCommand,
                addLeadingSeparator: true
            )
            menu.addItem(.separator())
            appendInspectItem(to: menu, point: request.pointInView, actions: actions, language: language, flag: didInvokeCommand)

        case .image:
            if let mediaURL {
                appendImageSection(to: menu, imageURL: mediaURL, actions: actions, language: language, flag: didInvokeCommand)
            }
            appendExtensionsSectionIfPresent(
                to: menu,
                items: request.extensionItems,
                actions: actions,
                flag: didInvokeCommand,
                addLeadingSeparator: true
            )
            menu.addItem(.separator())
            appendInspectItem(to: menu, point: request.pointInView, actions: actions, language: language, flag: didInvokeCommand)

        case .selection:
            if let selection {
                appendSelectionSection(
                    to: menu,
                    selection: selection,
                    searchEngine: searchEngine,
                    actions: actions,
                    language: language,
                    flag: didInvokeCommand
                )
            }
            menu.addItem(.separator())
            menu.addItem(
                makeActionItem(
                    title: PageContextMenuStrings.print(language),
                    identifier: .print,
                    keyEquivalent: "p",
                    modifiers: [.command],
                    flag: didInvokeCommand
                ) {
                    actions.onPrint?()
                }
            )
            appendExtensionsSectionIfPresent(
                to: menu,
                items: request.extensionItems,
                actions: actions,
                flag: didInvokeCommand,
                addLeadingSeparator: true
            )
            menu.addItem(.separator())
            appendDeveloperSection(to: menu, request: request, actions: actions, language: language, flag: didInvokeCommand)

        case .page:
            // 1:1 Brave Page Context Menu Structure:
            // Back / Forward / Reload
            // ---
            // Save As… / Print…
            // ---
            // Copy Page Link / Create QR Code for This Page
            // ---
            // Translate to <Current Language>
            // [Injected Chrome Extension Items / Submenus, e.g. Bitwarden]
            // ---
            // View Page Source / Inspect
            menu.addItem(
                makeActionItem(
                    title: PageContextMenuStrings.back(language),
                    identifier: .back,
                    keyEquivalent: "[",
                    modifiers: [.command],
                    isEnabled: request.canGoBack,
                    flag: didInvokeCommand
                ) {
                    actions.onGoBack?()
                }
            )
            menu.addItem(
                makeActionItem(
                    title: PageContextMenuStrings.forward(language),
                    identifier: .forward,
                    keyEquivalent: "]",
                    modifiers: [.command],
                    isEnabled: request.canGoForward,
                    flag: didInvokeCommand
                ) {
                    actions.onGoForward?()
                }
            )
            menu.addItem(
                makeActionItem(
                    title: PageContextMenuStrings.reload(language),
                    identifier: .reload,
                    keyEquivalent: "r",
                    modifiers: [.command],
                    flag: didInvokeCommand
                ) {
                    actions.onReload?()
                }
            )

            menu.addItem(.separator())

            menu.addItem(
                makeActionItem(
                    title: PageContextMenuStrings.saveAs(language),
                    identifier: .savePageAs,
                    keyEquivalent: "s",
                    modifiers: [.command],
                    flag: didInvokeCommand
                ) {
                    actions.onSavePageAs?()
                }
            )
            menu.addItem(
                makeActionItem(
                    title: PageContextMenuStrings.print(language),
                    identifier: .print,
                    keyEquivalent: "p",
                    modifiers: [.command],
                    flag: didInvokeCommand
                ) {
                    actions.onPrint?()
                }
            )

            menu.addItem(.separator())

            let pageURL = request.pageURL
            let pageTitle = request.pageTitle
            let hasPageURL = Self.normalizedNonEmpty(pageURL) != nil

            menu.addItem(
                makeActionItem(
                    title: PageContextMenuStrings.copyPageLink(language),
                    identifier: .copyPageLink,
                    isEnabled: hasPageURL,
                    flag: didInvokeCommand
                ) {
                    actions.onCopyPageLink?(pageURL)
                }
            )
            menu.addItem(
                makeActionItem(
                    title: PageContextMenuStrings.createQRCode(language),
                    identifier: .createQRCode,
                    isEnabled: hasPageURL,
                    flag: didInvokeCommand
                ) {
                    actions.onCreateQRCode?(pageURL, pageTitle)
                }
            )

            menu.addItem(.separator())

            menu.addItem(
                makeActionItem(
                    title: PageContextMenuStrings.translateToCurrentLanguage(language),
                    identifier: .translatePage,
                    isEnabled: hasPageURL,
                    flag: didInvokeCommand
                ) {
                    actions.onTranslatePage?(pageURL, language)
                }
            )

            // Directly beneath "Translate to …" (matching Brave Figure 1 layout where Bitwarden appears right below Translate)
            appendExtensionsSectionIfPresent(
                to: menu,
                items: request.extensionItems,
                actions: actions,
                flag: didInvokeCommand,
                addLeadingSeparator: false
            )

            menu.addItem(.separator())

            appendDeveloperSection(to: menu, request: request, actions: actions, language: language, flag: didInvokeCommand)
        }

        return menu
    }

    // MARK: - Section Builders

    private func appendLinkSection(
        to menu: NSMenu,
        linkURL: String,
        actions: PrismPageContextMenuActions,
        language: PrismLanguage,
        flag: CommandInvocationFlag
    ) {
        menu.addItem(
            makeActionItem(
                title: PageContextMenuStrings.openLinkInNewTab(language),
                identifier: .openLinkInNewTab,
                flag: flag
            ) {
                actions.onOpenLinkInNewTab?(linkURL)
            }
        )
        menu.addItem(
            makeActionItem(
                title: PageContextMenuStrings.openLinkInNewWindow(language),
                identifier: .openLinkInNewWindow,
                flag: flag
            ) {
                actions.onOpenLinkInNewWindow?(linkURL)
            }
        )
        menu.addItem(
            makeActionItem(
                title: PageContextMenuStrings.openLinkInPrivateWindow(language),
                identifier: .openLinkInPrivateWindow,
                flag: flag
            ) {
                actions.onOpenLinkInPrivateWindow?(linkURL)
            }
        )
        menu.addItem(
            makeActionItem(
                title: PageContextMenuStrings.copyLinkAddress(language),
                identifier: .copyLinkAddress,
                flag: flag
            ) {
                actions.onCopyLinkAddress?(linkURL)
            }
        )
    }

    private func appendImageSection(
        to menu: NSMenu,
        imageURL: String,
        actions: PrismPageContextMenuActions,
        language: PrismLanguage,
        flag: CommandInvocationFlag
    ) {
        menu.addItem(
            makeActionItem(
                title: PageContextMenuStrings.openImageInNewTab(language),
                identifier: .openImageInNewTab,
                flag: flag
            ) {
                actions.onOpenImageInNewTab?(imageURL)
            }
        )
        menu.addItem(
            makeActionItem(
                title: PageContextMenuStrings.saveImageAs(language),
                identifier: .saveImageAs,
                flag: flag
            ) {
                actions.onSaveImageAs?(imageURL)
            }
        )
        menu.addItem(
            makeActionItem(
                title: PageContextMenuStrings.copyImageAddress(language),
                identifier: .copyImageAddress,
                flag: flag
            ) {
                actions.onCopyImageAddress?(imageURL)
            }
        )
    }

    private func appendSelectionSection(
        to menu: NSMenu,
        selection: String,
        searchEngine: String,
        actions: PrismPageContextMenuActions,
        language: PrismLanguage,
        flag: CommandInvocationFlag
    ) {
        menu.addItem(
            makeActionItem(
                title: PageContextMenuStrings.copy(language),
                identifier: .copySelection,
                keyEquivalent: "c",
                modifiers: [.command],
                flag: flag
            ) {
                actions.onCopySelection?(selection)
            }
        )
        appendSelectionSearchAndAISection(
            to: menu,
            selection: selection,
            searchEngine: searchEngine,
            actions: actions,
            language: language,
            flag: flag
        )
    }

    private func appendSelectionSearchAndAISection(
        to menu: NSMenu,
        selection: String,
        searchEngine: String,
        actions: PrismPageContextMenuActions,
        language: PrismLanguage,
        flag: CommandInvocationFlag
    ) {
        let snippet = Self.selectionPreviewSnippet(from: selection)
        menu.addItem(
            makeActionItem(
                title: PageContextMenuStrings.searchSelection(
                    engineName: searchEngine,
                    snippet: snippet,
                    language: language
                ),
                identifier: .searchSelection,
                flag: flag
            ) {
                actions.onSearchSelection?(selection)
            }
        )
        menu.addItem(
            makeActionItem(
                title: PageContextMenuStrings.askOraAI(language),
                identifier: .askOraAI,
                flag: flag
            ) {
                actions.onAskOraAI?(selection)
            }
        )
    }

    private func appendEditableSection(
        to menu: NSMenu,
        actions: PrismPageContextMenuActions,
        language: PrismLanguage,
        flag: CommandInvocationFlag
    ) {
        menu.addItem(
            makeActionItem(
                title: PageContextMenuStrings.undo(language),
                identifier: .undo,
                keyEquivalent: "z",
                modifiers: [.command],
                flag: flag
            ) {
                actions.onUndo?()
            }
        )
        menu.addItem(
            makeActionItem(
                title: PageContextMenuStrings.redo(language),
                identifier: .redo,
                keyEquivalent: "z",
                modifiers: [.command, .shift],
                flag: flag
            ) {
                actions.onRedo?()
            }
        )

        menu.addItem(.separator())

        menu.addItem(
            makeActionItem(
                title: PageContextMenuStrings.cut(language),
                identifier: .cut,
                keyEquivalent: "x",
                modifiers: [.command],
                flag: flag
            ) {
                actions.onCut?()
            }
        )
        menu.addItem(
            makeActionItem(
                title: PageContextMenuStrings.copy(language),
                identifier: .copy,
                keyEquivalent: "c",
                modifiers: [.command],
                flag: flag
            ) {
                actions.onCopy?()
            }
        )
        menu.addItem(
            makeActionItem(
                title: PageContextMenuStrings.paste(language),
                identifier: .paste,
                keyEquivalent: "v",
                modifiers: [.command],
                flag: flag
            ) {
                actions.onPaste?()
            }
        )
        menu.addItem(
            makeActionItem(
                title: PageContextMenuStrings.selectAll(language),
                identifier: .selectAll,
                keyEquivalent: "a",
                modifiers: [.command],
                flag: flag
            ) {
                actions.onSelectAll?()
            }
        )
    }

    private func appendDeveloperSection(
        to menu: NSMenu,
        request: PrismPageContextMenuRequest,
        actions: PrismPageContextMenuActions,
        language: PrismLanguage,
        flag: CommandInvocationFlag
    ) {
        let pageURL = request.pageURL
        menu.addItem(
            makeActionItem(
                title: PageContextMenuStrings.viewPageSource(language),
                identifier: .viewPageSource,
                keyEquivalent: "u",
                modifiers: [.command, .option],
                isEnabled: Self.normalizedNonEmpty(pageURL) != nil,
                flag: flag
            ) {
                actions.onViewPageSource?(pageURL)
            }
        )
        appendInspectItem(
            to: menu,
            point: request.pointInView,
            actions: actions,
            language: language,
            flag: flag
        )
    }

    private func appendInspectItem(
        to menu: NSMenu,
        point: CGPoint,
        actions: PrismPageContextMenuActions,
        language: PrismLanguage,
        flag: CommandInvocationFlag
    ) {
        menu.addItem(
            makeActionItem(
                title: PageContextMenuStrings.inspect(language),
                identifier: .inspectElement,
                keyEquivalent: "i",
                modifiers: [.command, .option],
                flag: flag
            ) {
                actions.onInspectElement?(point)
            }
        )
    }

    // MARK: - Dynamic Chrome Extension Injection

    private func appendExtensionsSectionIfPresent(
        to menu: NSMenu,
        items: [PrismExtensionContextMenuItem],
        actions: PrismPageContextMenuActions,
        flag: CommandInvocationFlag,
        addLeadingSeparator: Bool
    ) {
        let validItems = items.filter { $0.isSeparator || !$0.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        guard !validItems.isEmpty else { return }

        if addLeadingSeparator && !menu.items.isEmpty && !(menu.items.last?.isSeparatorItem ?? false) {
            menu.addItem(.separator())
        }

        appendExtensionItems(validItems, to: menu, actions: actions, flag: flag, depth: 0)
    }

    private func appendExtensionItems(
        _ items: [PrismExtensionContextMenuItem],
        to menu: NSMenu,
        actions: PrismPageContextMenuActions,
        flag: CommandInvocationFlag,
        depth: Int
    ) {
        guard depth <= Self.maxExtensionSubmenuDepth else { return }

        for entry in items {
            if entry.isSeparator {
                if !menu.items.isEmpty && !(menu.items.last?.isSeparatorItem ?? false) {
                    menu.addItem(.separator())
                }
                continue
            }

            let trimmedTitle = entry.title.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedTitle.isEmpty else { continue }

            let menuItem: NSMenuItem
            if !entry.children.isEmpty && depth < Self.maxExtensionSubmenuDepth {
                menuItem = NSMenuItem(title: trimmedTitle, action: nil, keyEquivalent: "")
                menuItem.isEnabled = entry.isEnabled
                let submenu = NSMenu(title: trimmedTitle)
                submenu.autoenablesItems = false
                appendExtensionItems(
                    entry.children,
                    to: submenu,
                    actions: actions,
                    flag: flag,
                    depth: depth + 1
                )
                menuItem.submenu = submenu
            } else {
                let commandID = entry.commandID
                let trampoline = ContextMenuActionTrampoline(commandID: commandID) {
                    flag.wasInvoked = true
                    actions.onExecuteExtensionCommand?(commandID)
                }
                menuItem = NSMenuItem(
                    title: trimmedTitle,
                    action: #selector(ContextMenuActionTrampoline.invoke(_:)),
                    keyEquivalent: ""
                )
                menuItem.target = trampoline
                menuItem.representedObject = trampoline
                menuItem.isEnabled = entry.isEnabled
            }

            menuItem.tag = Int(entry.commandID)
            menuItem.identifier = PrismPageContextMenuItemIdentifier.extensionItemIdentifier(commandID: entry.commandID)

            let resolvedIconPath = Self.normalizedNonEmpty(entry.iconPath)
                ?? extensionIconPathResolver(entry.extensionID, trimmedTitle)
            if let resolvedIconPath, let iconImage = Self.loadExtensionIcon(atPath: resolvedIconPath) {
                menuItem.image = iconImage
            }

            menu.addItem(menuItem)
        }
    }

    // MARK: - Item & Icon Helpers

    private func makeActionItem(
        title: String,
        identifier: PrismPageContextMenuItemIdentifier,
        keyEquivalent: String = "",
        modifiers: NSEvent.ModifierFlags = [],
        isEnabled: Bool = true,
        flag: CommandInvocationFlag,
        handler: @escaping @MainActor () -> Void
    ) -> NSMenuItem {
        let trampoline = ContextMenuActionTrampoline {
            flag.wasInvoked = true
            handler()
        }
        let item = NSMenuItem(
            title: title,
            action: #selector(ContextMenuActionTrampoline.invoke(_:)),
            keyEquivalent: keyEquivalent
        )
        if !keyEquivalent.isEmpty {
            item.keyEquivalentModifierMask = modifiers
        }
        item.target = trampoline
        item.representedObject = trampoline
        item.identifier = identifier.itemIdentifier
        item.isEnabled = isEnabled
        return item
    }

    /// Loads a local extension PNG/image icon safely and normalizes it to crisp 16×16 pt.
    public static func loadExtensionIcon(atPath path: String) -> NSImage? {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.contains("\0"),
              FileManager.default.fileExists(atPath: trimmed)
        else {
            return nil
        }

        if let attrs = try? FileManager.default.attributesOfItem(atPath: trimmed),
           let fileSize = attrs[.size] as? NSNumber,
           fileSize.uint64Value == 0 || fileSize.uint64Value > maxIconFileBytes
        {
            return nil
        }

        guard let rawImage = NSImage(contentsOfFile: trimmed),
              rawImage.isValid,
              rawImage.size.width > 0,
              rawImage.size.height > 0
        else {
            return nil
        }

        let targetSize = Self.extensionIconSize
        let pixelSide = Int(targetSize.width * 2) // 32×32 px for crisp 16×16 pt Retina rendering
        var proposedRect = NSRect(origin: .zero, size: rawImage.size)
        if let sourceCGImage = rawImage.cgImage(forProposedRect: &proposedRect, context: nil, hints: nil),
           let cgContext = CGContext(
               data: nil,
               width: pixelSide,
               height: pixelSide,
               bitsPerComponent: 8,
               bytesPerRow: 0,
               space: CGColorSpaceCreateDeviceRGB(),
               bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
           )
        {
            cgContext.interpolationQuality = .high
            cgContext.draw(sourceCGImage, in: CGRect(x: 0, y: 0, width: pixelSide, height: pixelSide))
            if let scaledCGImage = cgContext.makeImage() {
                let scaled = NSImage(cgImage: scaledCGImage, size: targetSize)
                scaled.isTemplate = false
                return scaled
            }
        }

        rawImage.size = targetSize
        rawImage.isTemplate = false
        return rawImage
    }

    /// Resolves an installed extension's local icon file path safely within `record.installPath`.
    /// Supports both absolute paths already rooted inside `record.installPath` (as stored by
    /// `ChromeExtensionManager`) and manifest-relative paths (including leading-slash web paths).
    public static func resolveExtensionIconPath(for record: ChromeExtensionRecord) -> String? {
        guard let rawIconPath = normalizedNonEmpty(record.iconPath),
              !rawIconPath.contains("\0"),
              !rawIconPath.contains("\\")
        else {
            return nil
        }

        if rawIconPath.hasPrefix("/") {
            let baseURL = URL(fileURLWithPath: record.installPath, isDirectory: true)
                .standardizedFileURL
                .resolvingSymlinksInPath()
            let candidateURL = URL(fileURLWithPath: rawIconPath)
                .standardizedFileURL
                .resolvingSymlinksInPath()
            let basePrefix = baseURL.path.hasSuffix("/") ? baseURL.path : baseURL.path + "/"
            if candidateURL.path.hasPrefix(basePrefix),
               FileManager.default.fileExists(atPath: candidateURL.path)
            {
                return candidateURL.path
            }
        }

        return record.resolvedLocalFileURL(relativePath: rawIconPath)?.path
    }

    private static func defaultExtensionIconPathResolver(extensionID: String?, title: String) -> String? {
        let records = ChromeExtensionManager.shared.extensions
        if let extensionID = normalizedNonEmpty(extensionID),
           let match = records.first(where: { $0.id.caseInsensitiveCompare(extensionID) == .orderedSame }),
           let iconPath = resolveExtensionIconPath(for: match)
        {
            return iconPath
        }

        let lowerTitle = title.lowercased()
        if let match = records.first(where: { record in
            let lowerName = record.name.lowercased()
            return !lowerName.isEmpty && (lowerTitle == lowerName || lowerTitle.hasPrefix(lowerName) || lowerName.hasPrefix(lowerTitle))
        }),
           let iconPath = resolveExtensionIconPath(for: match)
        {
            return iconPath
        }

        return nil
    }

    private static func normalizedNonEmpty(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
