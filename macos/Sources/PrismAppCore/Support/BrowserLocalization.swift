import Combine
import Foundation
import os

// MARK: - Notification Name

public extension Notification.Name {
    /// Posted on the main thread whenever the active browser UI language changes.
    static let prismLocaleDidChange = Notification.Name("com.projectprism.browser.localeDidChange")
}

// MARK: - Supported UI Languages

/// Supported UI languages for Project Prism on macOS.
public enum PrismLanguage: String, CaseIterable, Identifiable, Sendable, Codable, Hashable {
    case zhHant = "zh-TW"
    case zhHans = "zh-CN"
    case english = "en"
    case japanese = "ja"

    public var id: String { rawValue }

    /// Canonical BCP-47 locale identifier matching `BrowserLanguageOption.catalog`.
    public var canonicalCode: String {
        switch self {
        case .zhHant:
            return "zh-TW"
        case .zhHans:
            return "zh-CN"
        case .english:
            return "en-US"
        case .japanese:
            return "ja"
        }
    }

    public var locale: Locale {
        Locale(identifier: canonicalCode)
    }

    public var nativeDisplayName: String {
        switch self {
        case .zhHant:
            return "繁體中文"
        case .zhHans:
            return "简体中文"
        case .english:
            return "English"
        case .japanese:
            return "日本語"
        }
    }

    /// Resolves any BCP-47 language tag (e.g. `zh-TW`, `zh-Hant`, `zh-CN`, `zh-Hans`, `en-US`, `ja-JP`)
    /// into one of the supported `PrismLanguage` variants.
    public static func resolve(from code: String) -> PrismLanguage {
        let normalized = code
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "_", with: "-")
            .lowercased()

        if normalized.isEmpty {
            return .zhHant
        }

        if normalized == "zh-tw"
            || normalized == "zh-hant"
            || normalized.hasPrefix("zh-hant-")
            || normalized == "zh-hk"
            || normalized == "zh-mo"
        {
            return .zhHant
        }

        if normalized == "zh-cn"
            || normalized == "zh-hans"
            || normalized.hasPrefix("zh-hans-")
            || normalized == "zh-sg"
        {
            return .zhHans
        }

        if normalized == "zh" || normalized.hasPrefix("zh-") {
            return .zhHant
        }

        if normalized == "ja" || normalized.hasPrefix("ja-") {
            return .japanese
        }

        if normalized == "en" || normalized.hasPrefix("en-") {
            return .english
        }

        return .english
    }

    /// Resolves the UI language from an ordered list of preferred BCP-47 language codes
    /// (such as `BrowserPreferencesStore.loadPreferredLanguages()`), honoring the primary entry.
    public static func resolve(preferredLanguages: [String]) -> PrismLanguage {
        for raw in preferredLanguages {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                return resolve(from: trimmed)
            }
        }
        return .zhHant
    }
}

// MARK: - Thread-Safe Localization State & Lookup (`PrismL10n`)

/// Thread-safe, `Sendable` localization query facade usable from both `@MainActor` UI code
/// and nonisolated models (e.g. menu enums, view models, and background tests).
public enum PrismL10n: Sendable {
    private struct ActiveLocaleState: Sendable {
        var language: PrismLanguage
        var languageCode: String
    }

    private static let stateLock: OSAllocatedUnfairLock<ActiveLocaleState> = {
        let initialLanguages = BrowserPreferencesStore(userDefaults: .standard).loadPreferredLanguages()
        let firstCode = initialLanguages.first(where: { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })
            ?? PrismLanguage.zhHant.canonicalCode
        let resolved = PrismLanguage.resolve(from: firstCode)
        return OSAllocatedUnfairLock(
            initialState: ActiveLocaleState(language: resolved, languageCode: firstCode)
        )
    }()

    /// Currently active UI language.
    public static var currentLanguage: PrismLanguage {
        stateLock.withLock { $0.language }
    }

    /// Currently active primary BCP-47 language code (e.g. `zh-TW`, `zh-CN`, `en-US`, `ja`).
    public static var currentLanguageCode: String {
        stateLock.withLock { $0.languageCode }
    }

    /// Updates the mirrored thread-safe locale state. Called by `BrowserLocalization`.
    fileprivate static func updateActiveLocale(language: PrismLanguage, code: String) {
        stateLock.withLock { state in
            state.language = language
            state.languageCode = code
        }
    }

    /// Returns the localized string for `key` in the currently active language.
    public static func t(_ key: String) -> String {
        t(key, language: currentLanguage)
    }

    /// Returns the localized string for `key` in an explicit `language`.
    public static func t(_ key: String, language: PrismLanguage) -> String {
        guard let entry = PrismLocalizationCatalog.entries[key] else {
            return key
        }
        return entry.value(for: language)
    }

    /// Returns the localized string for `key` with named `{placeholder}` substitutions.
    public static func t(
        _ key: String,
        language: PrismLanguage? = nil,
        replacing replacements: [String: String]
    ) -> String {
        var resolved = t(key, language: language ?? currentLanguage)
        for (placeholder, value) in replacements {
            resolved = resolved.replacingOccurrences(of: "{\(placeholder)}", with: value)
        }
        return resolved
    }
}

// MARK: - MainActor Observable Localization Coordinator

/// Non-isolated observer container ensuring `NotificationCenter` tokens are safely removed
/// in `deinit` under Swift 6 strict concurrency without accessing `@MainActor` properties.
private final class LocalizationObserverBox: @unchecked Sendable {
    private let lock = NSLock()
    private let center: NotificationCenter
    private var tokens: [NSObjectProtocol] = []

    init(center: NotificationCenter) {
        self.center = center
    }

    func add(_ token: NSObjectProtocol) {
        lock.lock()
        tokens.append(token)
        lock.unlock()
    }

    deinit {
        lock.lock()
        let current = tokens
        tokens.removeAll()
        lock.unlock()
        for token in current {
            center.removeObserver(token)
        }
    }
}

/// `@MainActor` singleton synchronizing Project Prism's active UI language with
/// `BrowserPreferencesStore` (`preferredLanguages`) and broadcasting `.prismLocaleDidChange`
/// for live macOS menu bar and SwiftUI view hot-reloading without restarting the app.
@MainActor
public final class BrowserLocalization: ObservableObject {
    public static let shared = BrowserLocalization()

    @Published public private(set) var currentLanguage: PrismLanguage
    @Published public private(set) var currentLanguageCode: String

    private let preferencesStore: BrowserPreferencesStore
    private let notificationCenter: NotificationCenter
    private let observerBox: LocalizationObserverBox

    public init(
        userDefaults: UserDefaults? = .standard,
        notificationCenter: NotificationCenter = .default
    ) {
        self.preferencesStore = BrowserPreferencesStore(userDefaults: userDefaults)
        self.notificationCenter = notificationCenter
        self.observerBox = LocalizationObserverBox(center: notificationCenter)

        let languages = preferencesStore.loadPreferredLanguages()
        let firstCode = Self.primaryCode(from: languages)
        let resolved = PrismLanguage.resolve(from: firstCode)

        self.currentLanguage = resolved
        self.currentLanguageCode = firstCode

        if userDefaults === UserDefaults.standard && notificationCenter === NotificationCenter.default {
            PrismL10n.updateActiveLocale(language: resolved, code: firstCode)
        }

        let token = notificationCenter.addObserver(
            forName: BrowserPreferencesBroadcast.didChangeLanguagesNotification,
            object: nil,
            queue: nil
        ) { [weak self] notification in
            let postedLanguages = notification.userInfo?[BrowserPreferencesBroadcast.preferredLanguagesUserInfoKey] as? [String]
            let postedCSV = notification.userInfo?[BrowserPreferencesBroadcast.acceptLanguageCSVUserInfoKey] as? String
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    self?.handleLanguagesNotification(
                        postedLanguages: postedLanguages,
                        postedCSV: postedCSV
                    )
                }
            } else {
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        self?.handleLanguagesNotification(
                            postedLanguages: postedLanguages,
                            postedCSV: postedCSV
                        )
                    }
                }
            }
        }
        observerBox.add(token)
    }

    /// Switches the active UI language by BCP-47 code (e.g. `"zh-TW"`, `"zh-CN"`, `"en-US"`, `"ja"`),
    /// optionally persisting it as the first preferred language in `BrowserPreferencesStore`,
    /// and broadcasts `.prismLocaleDidChange`.
    public func setLanguageCode(_ code: String, persist: Bool = false) {
        let trimmed = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        let resolved = PrismLanguage.resolve(from: trimmed)

        if persist {
            var languages = preferencesStore.loadPreferredLanguages()
            languages.removeAll { $0.caseInsensitiveCompare(trimmed) == .orderedSame }
            languages.insert(trimmed, at: 0)
            preferencesStore.saveStringArray(
                languages,
                forKey: BrowserPreferencesStore.Keys.preferredLanguages
            )
        }

        applyLocale(language: resolved, code: trimmed)
    }

    /// Switches the active UI language using a typed `PrismLanguage` enum case.
    public func setLanguage(_ language: PrismLanguage, persist: Bool = false) {
        setLanguageCode(language.canonicalCode, persist: persist)
    }

    /// Re-reads `BrowserPreferencesStore.loadPreferredLanguages()` and updates the active locale if changed.
    public func syncFromPreferences() {
        let languages = preferencesStore.loadPreferredLanguages()
        syncFromPreferredLanguages(languages)
    }

    /// Synchronizes the active UI language from an ordered `preferredLanguages` list.
    public func syncFromPreferredLanguages(_ languages: [String]) {
        let firstCode = Self.primaryCode(from: languages)
        let resolved = PrismLanguage.resolve(from: firstCode)
        applyLocale(language: resolved, code: firstCode)
    }

    /// Convenience instance lookup mirroring `PrismL10n.t(_:)`.
    public func t(_ key: String) -> String {
        PrismL10n.t(key, language: currentLanguage)
    }

    /// Convenience instance lookup with named `{placeholder}` replacements.
    public func t(_ key: String, replacing replacements: [String: String]) -> String {
        PrismL10n.t(key, language: currentLanguage, replacing: replacements)
    }

    // MARK: - Private

    private func handleLanguagesNotification(
        postedLanguages: [String]?,
        postedCSV: String?
    ) {
        if let postedLanguages, !postedLanguages.isEmpty {
            syncFromPreferredLanguages(postedLanguages)
            return
        }
        if let postedCSV, !postedCSV.isEmpty {
            let parsed = postedCSV
                .split(separator: ",")
                .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            if !parsed.isEmpty {
                syncFromPreferredLanguages(parsed)
                return
            }
        }
        syncFromPreferences()
    }

    private func applyLocale(language: PrismLanguage, code: String) {
        let changed = (currentLanguage != language) || (currentLanguageCode != code)
        if self === Self.shared {
            PrismL10n.updateActiveLocale(language: language, code: code)
        }
        guard changed else { return }

        currentLanguage = language
        currentLanguageCode = code

        notificationCenter.post(
            name: .prismLocaleDidChange,
            object: self,
            userInfo: [
                "language": language.rawValue,
                "languageCode": code,
            ]
        )
    }

    private static func primaryCode(from languages: [String]) -> String {
        for entry in languages {
            let trimmed = entry.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                return trimmed
            }
        }
        return PrismLanguage.zhHant.canonicalCode
    }
}

// MARK: - Translation Catalog (zh-TW / zh-CN / en / ja)

private struct LocalizedEntry: Sendable {
    let zhHant: String
    let zhHans: String
    let en: String
    let ja: String

    init(_ zhHant: String, _ zhHans: String, _ en: String, _ ja: String) {
        self.zhHant = zhHant
        self.zhHans = zhHans
        self.en = en
        self.ja = ja
    }

    func value(for language: PrismLanguage) -> String {
        switch language {
        case .zhHant:
            return zhHant
        case .zhHans:
            return zhHans
        case .english:
            return en
        case .japanese:
            return ja
        }
    }
}

private enum PrismLocalizationCatalog {
    static let entries: [String: LocalizedEntry] = [
        // MARK: macOS Top Menu Bar — Application Menu
        "menu.app.settings": LocalizedEntry("設定…", "设置…", "Settings…", "設定…"),
        "menu.app.check_for_updates": LocalizedEntry("檢查更新…", "检查更新…", "Check for Updates…", "アップデートを確認…"),
        "menu.app.stop_agent": LocalizedEntry("停止作用中的 AI 代理", "停止活动中的 AI 代理", "Stop Active AI Agent", "実行中の AI エージェントを停止"),
        "menu.app.hide": LocalizedEntry("隱藏 Prism", "隐藏 Prism", "Hide Prism", "Prism を隠す"),
        "menu.app.hide_others": LocalizedEntry("隱藏其他", "隐藏其他", "Hide Others", "ほかを隠す"),
        "menu.app.show_all": LocalizedEntry("顯示全部", "全部显示", "Show All", "すべてを表示"),
        "menu.app.quit": LocalizedEntry("結束 Prism", "退出 Prism", "Quit Prism", "Prism を終了"),

        // MARK: macOS Top Menu Bar — File Menu
        "menu.file.title": LocalizedEntry("檔案", "文件", "File", "ファイル"),
        "menu.file.new_window": LocalizedEntry("新增視窗", "新建窗口", "New Window", "新規ウインドウ"),
        "menu.file.new_private_window": LocalizedEntry("新增無痕視窗", "新建无痕窗口", "New Private Window", "新規プライベートウインドウ"),
        "menu.file.new_tab": LocalizedEntry("新增分頁", "新建标签页", "New Tab", "新規タブ"),
        "menu.file.reopen_closed_tab": LocalizedEntry("重新開啟關閉的分頁", "重新打开关闭的标签页", "Reopen Closed Tab", "閉じたタブを開き直す"),
        "menu.file.open_location": LocalizedEntry("開啟位置…", "打开位置…", "Open Location…", "場所を開く…"),
        "menu.file.close_tab": LocalizedEntry("關閉分頁", "关闭标签页", "Close Tab", "タブを閉じる"),
        "menu.file.save_page_as": LocalizedEntry("將網頁另存為…", "将网页另存为…", "Save Page As…", "ページを別名で保存…"),
        "menu.file.print": LocalizedEntry("列印…", "打印…", "Print…", "プリント…"),

        // MARK: macOS Top Menu Bar — Edit Menu
        "menu.edit.title": LocalizedEntry("編輯", "编辑", "Edit", "編集"),
        "menu.edit.undo": LocalizedEntry("還原", "撤销", "Undo", "取り消す"),
        "menu.edit.redo": LocalizedEntry("重做", "重做", "Redo", "やり直す"),
        "menu.edit.cut": LocalizedEntry("剪下", "剪切", "Cut", "カット"),
        "menu.edit.copy": LocalizedEntry("拷貝", "复制", "Copy", "コピー"),
        "menu.edit.paste": LocalizedEntry("貼上", "粘贴", "Paste", "ペースト"),
        "menu.edit.select_all": LocalizedEntry("全選", "全选", "Select All", "すべてを選択"),
        "menu.edit.find": LocalizedEntry("尋找…", "查找…", "Find…", "検索…"),

        // MARK: macOS Top Menu Bar — View Menu
        "menu.view.title": LocalizedEntry("檢視", "显示", "View", "表示"),
        "menu.view.always_show_bookmarks_bar": LocalizedEntry("總是顯示書籤列", "始终显示书签栏", "Always Show Bookmarks Bar", "ブックマークバーを常に表示"),
        "menu.view.toggle_side_panel": LocalizedEntry("切換側邊欄", "切换侧边栏", "Toggle Side Panel", "サイドパネルを切り替え"),
        "menu.view.reload_page": LocalizedEntry("重新載入頁面", "重新加载页面", "Reload Page", "ページを再読み込み"),
        "menu.view.stop_loading": LocalizedEntry("停止載入", "停止加载", "Stop Loading", "読み込みを停止"),
        "menu.view.actual_size": LocalizedEntry("實際大小", "实际大小", "Actual Size", "実際のサイズ"),
        "menu.view.zoom_in": LocalizedEntry("放大", "放大", "Zoom In", "拡大"),
        "menu.view.zoom_out": LocalizedEntry("縮小", "缩小", "Zoom Out", "縮小"),
        "menu.view.downloads": LocalizedEntry("下載", "下载", "Downloads", "ダウンロード"),
        "menu.view.extensions": LocalizedEntry("擴充功能", "扩展程序", "Extensions", "拡張機能"),
        "menu.view.developer_tools": LocalizedEntry("開發人員工具", "开发者工具", "Developer Tools", "デベロッパーツール"),
        "menu.view.view_page_source": LocalizedEntry("檢視網頁原始碼", "查看网页源代码", "View Page Source", "ページのソースを表示"),
        "menu.view.toggle_full_screen": LocalizedEntry("進入或結束全螢幕", "切换全屏", "Toggle Full Screen", "フルスクリーンを切り替え"),

        // MARK: macOS Top Menu Bar — History Menu
        "menu.history.title": LocalizedEntry("歷史紀錄", "历史记录", "History", "履歴"),
        "menu.history.back": LocalizedEntry("上一頁", "后退", "Back", "戻る"),
        "menu.history.forward": LocalizedEntry("下一頁", "前进", "Forward", "進む"),
        "menu.history.show_full_history": LocalizedEntry("顯示完整歷史紀錄", "显示完整历史记录", "Show Full History", "全履歴を表示"),
        "menu.history.clear_browsing_data": LocalizedEntry("刪除瀏覽資料…", "清除浏览数据…", "Delete Browsing Data…", "閲覧履歴データを削除…"),

        // MARK: macOS Top Menu Bar — Bookmarks Menu
        "menu.bookmarks.title": LocalizedEntry("書籤", "书签", "Bookmarks", "ブックマーク"),
        "menu.bookmarks.bookmark_this_tab": LocalizedEntry("將此分頁加入書籤", "将此标签页加入书签", "Bookmark This Tab", "このタブをブックマークに追加"),
        "menu.bookmarks.manager": LocalizedEntry("書籤管理員", "书签管理器", "Bookmark Manager", "ブックマークマネージャ"),
        "menu.bookmarks.toggle_bar": LocalizedEntry("顯示／隱藏書籤列", "显示/隐藏书签栏", "Show / Hide Bookmarks Bar", "ブックマークバーを表示／非表示"),
        "menu.bookmarks.show_bar": LocalizedEntry("顯示書籤列", "显示书签栏", "Show Bookmarks Bar", "ブックマークバーを表示"),
        "menu.bookmarks.hide_bar": LocalizedEntry("隱藏書籤列", "隐藏书签栏", "Hide Bookmarks Bar", "ブックマークバーを非表示"),
        "menu.bookmarks.import": LocalizedEntry("匯入書籤和設定…", "导入书签和设置…", "Import Bookmarks and Settings…", "ブックマークと設定をインポート…"),

        // MARK: macOS Top Menu Bar — Window Menu
        "menu.window.title": LocalizedEntry("視窗", "窗口", "Window", "ウインドウ"),
        "menu.window.minimize": LocalizedEntry("縮小", "最小化", "Minimize", "しまう"),
        "menu.window.zoom": LocalizedEntry("縮放", "缩放", "Zoom", "拡大／縮小"),
        "menu.window.next_tab": LocalizedEntry("選擇下一個分頁", "选择下一个标签页", "Select Next Tab", "次のタブを選択"),
        "menu.window.previous_tab": LocalizedEntry("選擇上一個分頁", "选择上一个标签页", "Select Previous Tab", "前のタブを選択"),
        "menu.window.select_tab": LocalizedEntry("選擇分頁 {index}", "选择标签页 {index}", "Select Tab {index}", "タブ {index} を選択"),
        "menu.window.select_last_tab": LocalizedEntry("選擇最後一個分頁", "选择最后一个标签页", "Select Last Tab", "最後のタブを選択"),

        // MARK: Toolbar Legacy NSMenu Extras
        "menu.toolbar.new_tab": LocalizedEntry("新分頁", "新标签页", "New Tab", "新規タブ"),
        "menu.toolbar.new_window": LocalizedEntry("新視窗", "新窗口", "New Window", "新規ウインドウ"),
        "menu.toolbar.no_history": LocalizedEntry("尚無歷史紀錄", "暂无历史记录", "No History", "履歴はありません"),
        "menu.toolbar.import_history": LocalizedEntry("匯入瀏覽紀錄…", "导入浏览记录…", "Import History…", "履歴をインポート…"),
        "menu.toolbar.zoom": LocalizedEntry("縮放", "缩放", "Zoom", "ズーム"),
        "menu.toolbar.find_in_page": LocalizedEntry("頁內尋找…", "页内查找…", "Find in Page…", "ページ内を検索…"),

        // MARK: Brave Overflow Menu Popover (`☰`)
        "overflow.new_tab": LocalizedEntry("新增分頁", "新建标签页", "New Tab", "新しいタブ"),
        "overflow.new_window": LocalizedEntry("新增視窗", "新建窗口", "New Window", "新しいウインドウ"),
        "overflow.new_incognito_window": LocalizedEntry("新增無痕式視窗", "新建无痕窗口", "New Private Window", "新しいプライベートウインドウ"),
        "overflow.ora_ai": LocalizedEntry("Ora AI", "Ora AI", "Ora AI", "Ora AI"),
        "overflow.profiles": LocalizedEntry("設定檔", "个人资料", "Profiles", "プロフィール"),
        "overflow.sidebar": LocalizedEntry("側邊欄", "侧边栏", "Sidebar", "サイドバー"),
        "overflow.sidebar.on": LocalizedEntry("開啟", "开启", "On", "オン"),
        "overflow.sidebar.auto_hide": LocalizedEntry("自動隱藏", "自动隐藏", "Auto-hide", "自動非表示"),
        "overflow.sidebar.off": LocalizedEntry("關閉", "关闭", "Off", "オフ"),
        "overflow.passwords_and_autofill": LocalizedEntry("密碼和自動填入", "密码和自动填充", "Passwords & Autofill", "パスワードと自動入力"),
        "overflow.password_manager": LocalizedEntry("密碼管理員", "密码管理器", "Password Manager", "パスワードマネージャ"),
        "overflow.payment_methods": LocalizedEntry("付款方式", "付款方式", "Payment Methods", "お支払い方法"),
        "overflow.addresses": LocalizedEntry("地址和其他資訊", "地址和其他信息", "Addresses & More", "住所やその他の情報"),
        "overflow.history": LocalizedEntry("記錄", "历史记录", "History", "履歴"),
        "overflow.history_full": LocalizedEntry("歷史記錄", "历史记录", "History", "履歴を表示"),
        "overflow.reopen_closed_tab": LocalizedEntry("重新開啟關閉的分頁", "重新打开关闭的标签页", "Reopen Closed Tab", "閉じたタブを開き直す"),
        "overflow.recently_closed": LocalizedEntry("最近關閉", "最近关闭", "Recently Closed", "最近閉じたタブ"),
        "overflow.recent_visits": LocalizedEntry("近期造訪", "最近访问", "Recent", "最近の履歴"),
        "overflow.no_recent_history": LocalizedEntry("尚無瀏覽記錄", "暂无浏览记录", "No recent history", "履歴はありません"),
        "overflow.bookmarks_and_lists": LocalizedEntry("書籤和清單", "书签和列表", "Bookmarks & Lists", "ブックマークとリスト"),
        "overflow.show_bookmarks_bar": LocalizedEntry("顯示書籤列", "显示书签栏", "Show Bookmarks Bar", "ブックマークバーを表示"),
        "overflow.hide_bookmarks_bar": LocalizedEntry("隱藏書籤列", "隐藏书签栏", "Hide Bookmarks Bar", "ブックマークバーを非表示"),
        "overflow.bookmark_manager": LocalizedEntry("書籤管理員", "书签管理器", "Bookmark Manager", "ブックマークマネージャ"),
        "overflow.bookmark_this_tab": LocalizedEntry("將此分頁加入書籤", "将此标签页加入书签", "Bookmark This Tab", "このタブをブックマークに追加"),
        "overflow.import_bookmarks": LocalizedEntry("匯入書籤和設定", "导入书签和设置", "Import Bookmarks & Settings", "ブックマークと設定をインポート"),
        "overflow.saved_bookmarks": LocalizedEntry("書籤", "书签", "Bookmarks", "ブックマーク"),
        "overflow.no_bookmarks": LocalizedEntry("尚無書籤", "暂无书签", "No bookmarks yet", "ブックマークはありません"),
        "overflow.downloads": LocalizedEntry("下載", "下载", "Downloads", "ダウンロード"),
        "overflow.extensions": LocalizedEntry("擴充功能", "扩展程序", "Extensions", "拡張機能"),
        "overflow.manage_extensions": LocalizedEntry("管理擴充功能", "管理扩展程序", "Manage Extensions", "拡張機能を管理"),
        "overflow.extension_store": LocalizedEntry("擴充功能商店", "扩展商店", "Chrome Web Store", "拡張機能ストア"),
        "overflow.delete_browsing_data": LocalizedEntry("刪除瀏覽資料...", "清除浏览数据...", "Delete Browsing Data...", "閲覧履歴データを削除..."),
        "overflow.zoom": LocalizedEntry("縮放", "缩放", "Zoom", "ズーム"),
        "overflow.zoom_in": LocalizedEntry("放大", "放大", "Zoom In", "拡大"),
        "overflow.zoom_out": LocalizedEntry("縮小", "缩小", "Zoom Out", "縮小"),
        "overflow.zoom_reset_help": LocalizedEntry("重設為 100%", "重置为 100%", "Reset to 100%", "100% にリセット"),
        "overflow.enter_fullscreen": LocalizedEntry("進入全螢幕", "进入全屏", "Enter Full Screen", "フルスクリーンにする"),
        "overflow.exit_fullscreen": LocalizedEntry("結束全螢幕", "退出全屏", "Exit Full Screen", "フルスクリーンを解除"),
        "overflow.print": LocalizedEntry("列印...", "打印...", "Print...", "プリント..."),
        "overflow.find_and_edit": LocalizedEntry("尋找並編輯", "查找和编辑", "Find & Edit", "検索と編集"),
        "overflow.find": LocalizedEntry("尋找", "查找", "Find", "検索"),
        "overflow.cut": LocalizedEntry("剪下", "剪切", "Cut", "カット"),
        "overflow.copy": LocalizedEntry("複製", "复制", "Copy", "コピー"),
        "overflow.paste": LocalizedEntry("貼上", "粘贴", "Paste", "ペースト"),
        "overflow.save_and_share": LocalizedEntry("儲存並分享", "保存和分享", "Save & Share", "保存と共有"),
        "overflow.save_page_as": LocalizedEntry("將網頁另存為...", "将网页另存为...", "Save Page As...", "ページを別名で保存..."),
        "overflow.copy_link": LocalizedEntry("複製連結", "复制链接", "Copy Link", "リンクをコピー"),
        "overflow.share": LocalizedEntry("分享...", "分享...", "Share...", "共有..."),
        "overflow.more_tools": LocalizedEntry("更多工具", "更多工具", "More Tools", "その他のツール"),
        "overflow.developer_tools": LocalizedEntry("開發人員工具", "开发者工具", "Developer Tools", "デベロッパーツール"),
        "overflow.view_page_source": LocalizedEntry("檢視網頁原始碼", "查看网页源代码", "View Page Source", "ページのソースを表示"),
        "overflow.task_and_memory": LocalizedEntry("效能與系統", "性能与系统", "Performance & System", "パフォーマンスとシステム"),
        "overflow.help": LocalizedEntry("說明", "帮助", "Help", "ヘルプ"),
        "overflow.about": LocalizedEntry("關於 Prism", "关于 Prism", "About Prism", "Prism について"),
        "overflow.check_for_updates": LocalizedEntry("檢查更新…", "检查更新…", "Check for Updates…", "アップデートを確認…"),
        "overflow.settings": LocalizedEntry("設定", "设置", "Settings", "設定"),
        "overflow.back": LocalizedEntry("返回", "返回", "Back", "戻る"),

        // MARK: New Tab Dashboard (`prism://newtab`)
        "newtab.open_settings": LocalizedEntry("設定", "设置", "Settings", "設定"),
        "newtab.search_placeholder": LocalizedEntry("搜尋或輸入網址", "搜索或输入网址", "Search or enter URL", "検索または URL を入力"),
        "newtab.stats.title": LocalizedEntry("統計", "统计", "Stats", "統計"),
        "newtab.stats.trackers_blocked": LocalizedEntry("已封鎖追蹤器與廣告", "已拦截跟踪器和广告", "Trackers & ads blocked", "ブロックしたトラッカーと広告"),
        "newtab.stats.bandwidth_saved": LocalizedEntry("節省頻寬", "节省流量", "Bandwidth saved", "節約した通信量"),
        "newtab.stats.time_saved": LocalizedEntry("節省時間", "节省时间", "Time saved", "節約した時間"),
        "newtab.quick_access.title": LocalizedEntry("常用網站", "常用网站", "Top Sites", "よくアクセスするサイト"),
        "newtab.quick_access.empty": LocalizedEntry("尚無常用網站", "暂无常用网站", "No top sites yet", "よくアクセスするサイトはありません"),
        "newtab.quick_access.import": LocalizedEntry("匯入書籤", "导入书签", "Import Bookmarks", "ブックマークをインポート"),
        "unit.seconds": LocalizedEntry("秒", "秒", "sec", "秒"),
        "unit.minutes": LocalizedEntry("分鐘", "分钟", "min", "分"),

        // MARK: History Management Page (`prism://history`)
        "history.title": LocalizedEntry("歷史紀錄", "历史记录", "History", "履歴"),
        "history.search_placeholder": LocalizedEntry("搜尋歷史紀錄", "搜索历史记录", "Search history", "履歴を検索"),
        "history.import": LocalizedEntry("匯入紀錄", "导入记录", "Import", "インポート"),
        "history.delete_data": LocalizedEntry("刪除瀏覽資料…", "清除浏览数据…", "Delete Browsing Data…", "閲覧履歴データを削除…"),
        "history.count_badge": LocalizedEntry("{count} 筆", "{count} 项", "{count} items", "{count} 件"),
        "history.empty": LocalizedEntry("尚無瀏覽紀錄", "暂无浏览记录", "No browsing history", "閲覧履歴はありません"),
        "history.no_matches": LocalizedEntry("找不到相符的紀錄", "未找到匹配的记录", "No matching history", "一致する履歴がありません"),
        "history.clear_search": LocalizedEntry("清除搜尋", "清除搜索", "Clear search", "検索をクリア"),
        "history.visit_count": LocalizedEntry("{count} 次", "{count} 次", "{count}×", "{count} 回"),
        "history.delete_entry_help": LocalizedEntry("刪除此項目", "删除此项", "Remove entry", "この項目を削除"),

        // MARK: Bookmarks Manager Page (`prism://bookmarks`)
        "bookmarks.title": LocalizedEntry("書籤", "书签", "Bookmarks", "ブックマーク"),
        "bookmarks.search_placeholder": LocalizedEntry("搜尋書籤", "搜索书签", "Search bookmarks", "ブックマークを検索"),
        "bookmarks.import": LocalizedEntry("匯入書籤", "导入书签", "Import Bookmarks", "ブックマークをインポート"),
        "bookmarks.folder.all": LocalizedEntry("全部書籤", "全部书签", "All Bookmarks", "すべてのブックマーク"),
        "bookmarks.folder.bar": LocalizedEntry("書籤列", "书签栏", "Bookmarks Bar", "ブックマークバー"),
        "bookmarks.folder.other": LocalizedEntry("其他書籤", "其他书签", "Other Bookmarks", "その他のブックマーク"),
        "bookmarks.folder.mobile": LocalizedEntry("行動版書籤", "移动设备书签", "Mobile Bookmarks", "モバイルのブックマーク"),
        "bookmarks.folder.section_folders": LocalizedEntry("資料夾", "文件夹", "Folders", "フォルダ"),
        "bookmarks.count_badge": LocalizedEntry("{count} 個", "{count} 个", "{count}", "{count} 件"),
        "bookmarks.add.heading": LocalizedEntry("新增書籤", "添加书签", "Add Bookmark", "ブックマークを追加"),
        "bookmarks.add.name_placeholder": LocalizedEntry("名稱", "名称", "Name", "名前"),
        "bookmarks.add.url_placeholder": LocalizedEntry("網址", "网址", "URL", "URL"),
        "bookmarks.add.button": LocalizedEntry("加入", "添加", "Add", "追加"),
        "bookmarks.add.error_empty": LocalizedEntry("請輸入網址", "请输入网址", "Enter a URL", "URL を入力してください"),
        "bookmarks.add.error_scheme": LocalizedEntry("僅支援 http:// 或 https:// 網址", "仅支持 http:// 或 https:// 网址", "Only http:// and https:// URLs are supported", "http:// または https:// の URL のみ対応しています"),
        "bookmarks.add.error_invalid": LocalizedEntry("請輸入有效的網址", "请输入有效的网址", "Enter a valid URL", "有効な URL を入力してください"),
        "bookmarks.empty": LocalizedEntry("此資料夾尚無書籤", "此文件夹暂无书签", "No bookmarks in this folder", "このフォルダにブックマークはありません"),
        "bookmarks.no_matches": LocalizedEntry("找不到相符的書籤", "未找到匹配的书签", "No matching bookmarks", "一致するブックマークがありません"),
        "bookmarks.delete_help": LocalizedEntry("移除書籤", "移除书签", "Delete bookmark", "ブックマークを削除"),

        // MARK: Downloads Management Page (`prism://downloads`)
        "downloads.title": LocalizedEntry("下載", "下载", "Downloads", "ダウンロード"),
        "downloads.search_placeholder": LocalizedEntry("搜尋下載項目", "搜索下载项", "Search downloads", "ダウンロードを検索"),
        "downloads.clear_completed": LocalizedEntry("清除已完成", "清除已完成", "Clear Completed", "完了済みを消去"),
        "downloads.location": LocalizedEntry("儲存位置", "保存位置", "Save location", "保存先"),
        "downloads.change_location": LocalizedEntry("變更位置", "更改位置", "Change", "変更"),
        "downloads.empty": LocalizedEntry("尚無下載項目", "暂无下载项", "No downloads", "ダウンロードはありません"),
        "downloads.no_matches": LocalizedEntry("找不到相符的下載項目", "未找到匹配的下载项", "No matching downloads", "一致するダウンロードがありません"),
        "downloads.untitled": LocalizedEntry("未命名檔案", "未命名文件", "Untitled", "名称未設定"),
        "downloads.canceled": LocalizedEntry("已取消", "已取消", "Canceled", "キャンセル済み"),
        "downloads.incomplete": LocalizedEntry("未完成", "未完成", "Incomplete", "未完了"),
        "downloads.cancel": LocalizedEntry("取消", "取消", "Cancel", "キャンセル"),
        "downloads.show_in_finder": LocalizedEntry("在 Finder 中顯示", "在访达中显示", "Show in Finder", "Finder で表示"),
        "downloads.open_file": LocalizedEntry("開啟", "打开", "Open", "開く"),

        // MARK: Shields Popover
        "shields.title": LocalizedEntry("防護", "防护", "Shields", "シールド"),
        "shields.blocked": LocalizedEntry("已封鎖", "已拦截", "Blocked", "ブロック済み"),
        "shields.protection_level": LocalizedEntry("防護等級", "防护级别", "Protection", "保護レベル"),
        "shields.mode.standard": LocalizedEntry("標準", "标准", "Standard", "標準"),
        "shields.mode.aggressive": LocalizedEntry("嚴格", "严格", "Aggressive", "厳格"),
        "shields.mode.paused": LocalizedEntry("暫停", "暂停", "Paused", "停止"),
        "shields.desc.standard": LocalizedEntry("封鎖追蹤器與廣告", "拦截跟踪器和广告", "Blocks trackers & ads", "トラッカーと広告をブロック"),
        "shields.desc.aggressive": LocalizedEntry("嚴格封鎖追蹤器、廣告與指令碼", "严格拦截跟踪器、广告和脚本", "Strictly blocks trackers, ads & scripts", "トラッカー・広告・スクリプトを厳格にブロック"),
        "shields.desc.paused": LocalizedEntry("已對此網站暫停防護", "已对此网站暂停防护", "Shields are paused for this site", "このサイトではシールドを停止中"),

        // MARK: Page Summary / Research Popover
        "research.title": LocalizedEntry("頁面摘要", "页面摘要", "Page Summary", "ページ要約"),
        "research.summarize": LocalizedEntry("摘要此頁", "摘要此页", "Summarize", "このページを要約"),
        "research.compare_side_panel": LocalizedEntry("比對側邊欄", "对比侧边栏", "Compare Side Panel", "サイドパネルと比較"),
        "research.col.dimension": LocalizedEntry("項目", "项目", "Topic", "項目"),
        "research.col.current_tab": LocalizedEntry("目前分頁", "当前标签页", "Current Tab", "現在のタブ"),
        "research.col.side_panel": LocalizedEntry("側邊欄", "侧边栏", "Side Panel", "サイドパネル"),
        "research.sources": LocalizedEntry("來源", "来源", "Sources", "出典"),
        "research.empty": LocalizedEntry("摘要目前頁面，或與側邊欄頁面進行比對。", "摘要当前页面，或与侧边栏页面进行对比。", "Summarize this page or compare it with the side panel.", "現在のページを要約するか、サイドパネルのページと比較します。"),
        "research.dismiss_error": LocalizedEntry("關閉", "关闭", "Dismiss", "閉じる"),
    ]
}
