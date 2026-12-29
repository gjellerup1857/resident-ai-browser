import AppKit
import Foundation
import SwiftUI

// ============================================================================
// Project Prism for macOS — Native Semantic History Search & Memory Banner UI
// ============================================================================
// Pure native SwiftUI views designed for safe embedding inside `prism://history`
// and the Ora AI sidebar panel:
// - Clean, concise browser-native copy aligned with `BrowserLocalization.shared`
// - Zero sticky success banners; zero marketing prose
// - CJK IME-safe search field via `NativeIMETextField`
// - Safe AppKit hosting via `MemorySafeHostingView` (`sizingOptions = []`, `noIntrinsicMetric`)

/// Non-expanding `NSHostingView` wrapper ensuring embedded memory SwiftUI views never push out
/// or inflate the enclosing `NSWindow` or side-panel height.
@MainActor
public final class MemorySafeHostingView<Content: View>: NSHostingView<Content> {
    public required init(rootView: Content) {
        super.init(rootView: rootView)
        if #available(macOS 13.0, *) {
            self.sizingOptions = []
        }
        wantsLayer = true
        layer?.masksToBounds = true
        setContentHuggingPriority(.init(1), for: .horizontal)
        setContentHuggingPriority(.init(1), for: .vertical)
        setContentCompressionResistancePriority(.init(1), for: .horizontal)
        setContentCompressionResistancePriority(.init(1), for: .vertical)
    }

    @available(*, unavailable)
    @MainActor @objc required dynamic init?(coder aDecoder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    public override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: NSView.noIntrinsicMetric)
    }
}

// MARK: - Localized Copy Helper (4 Languages Aligned with `BrowserLocalization`)

private enum MemoryCopy {
    static func semanticTitle(_ lang: PrismLanguage) -> String {
        switch lang {
        case .zhHant: return "語意檢索"
        case .zhHans: return "语义检索"
        case .english: return "Semantic Search"
        case .japanese: return "セマンティック検索"
        }
    }

    static func placeholder(_ lang: PrismLanguage) -> String {
        switch lang {
        case .zhHant: return "輸入自然語言回溯紀錄（例如：上週看過講 Cloudflare Workers 記憶體限制的文章）"
        case .zhHans: return "输入自然语言回溯记录（例如：上周看过讲 Cloudflare Workers 内存限制的文章）"
        case .english: return "Describe a page you read (e.g. last week article about Cloudflare Workers memory limits)"
        case .japanese: return "自然言語で履歴を検索（例：先週読んだ Cloudflare Workers のメモリ制限の記事）"
        }
    }

    static func searchButton(_ lang: PrismLanguage) -> String {
        switch lang {
        case .zhHant: return "搜尋"
        case .zhHans: return "搜索"
        case .english: return "Search"
        case .japanese: return "検索"
        }
    }

    static func clearMemory(_ lang: PrismLanguage) -> String {
        switch lang {
        case .zhHant: return "清空記憶"
        case .zhHans: return "清空记忆"
        case .english: return "Clear Memory"
        case .japanese: return "メモリを消去"
        }
    }

    static func confirmClear(_ lang: PrismLanguage) -> String {
        switch lang {
        case .zhHant: return "確認清空"
        case .zhHans: return "确认清空"
        case .english: return "Confirm Clear"
        case .japanese: return "消去を確定"
        }
    }

    static func cancel(_ lang: PrismLanguage) -> String {
        switch lang {
        case .zhHant: return "取消"
        case .zhHans: return "取消"
        case .english: return "Cancel"
        case .japanese: return "キャンセル"
        }
    }

    static func indexedCount(_ count: Int, _ lang: PrismLanguage) -> String {
        switch lang {
        case .zhHant: return "\(count) 筆本機記憶"
        case .zhHans: return "\(count) 条本地记忆"
        case .english: return "\(count) local memories"
        case .japanese: return "\(count) 件のローカル記録"
        }
    }

    static func noMatches(_ lang: PrismLanguage) -> String {
        switch lang {
        case .zhHant: return "找不到相符的本機閱讀紀錄"
        case .zhHans: return "未找到相符的本地阅读记录"
        case .english: return "No matching local reading history"
        case .japanese: return "一致するローカル閲覧記録がありません"
        }
    }

    static func deleteEntryHelp(_ lang: PrismLanguage) -> String {
        switch lang {
        case .zhHant: return "移除此筆記憶"
        case .zhHans: return "移除此条记忆"
        case .english: return "Remove memory"
        case .japanese: return "この記録を削除"
        }
    }

    static func relatedBadge(_ lang: PrismLanguage) -> String {
        switch lang {
        case .zhHant: return "相關閱讀"
        case .zhHans: return "相关阅读"
        case .english: return "Related"
        case .japanese: return "関連記事"
        }
    }

    static func conflictBadge(_ lang: PrismLanguage) -> String {
        switch lang {
        case .zhHant: return "觀點差異"
        case .zhHans: return "观点差异"
        case .english: return "Conflicting Claim"
        case .japanese: return "見解の相違"
        }
    }

    static func bannerTitle(hasConflict: Bool, count: Int, _ lang: PrismLanguage) -> String {
        switch lang {
        case .zhHant:
            return hasConflict ? "發現 \(count) 筆過往閱讀關聯與差異" : "\(count) 筆過往相關閱讀"
        case .zhHans:
            return hasConflict ? "发现 \(count) 条过往阅读关联与差异" : "\(count) 条过往相关阅读"
        case .english:
            return hasConflict ? "\(count) related & conflicting memories" : "\(count) related memories"
        case .japanese:
            return hasConflict ? "\(count) 件の関連・相違のある記録" : "\(count) 件の関連する記録"
        }
    }

    static func openArticle(_ lang: PrismLanguage) -> String {
        switch lang {
        case .zhHant: return "開啟原文"
        case .zhHans: return "打开原文"
        case .english: return "Open"
        case .japanese: return "開く"
        }
    }
}

// MARK: - Shared Brave Nala Visual Tokens

private struct MemoryPalette {
    let colorScheme: ColorScheme
    var isDark: Bool { colorScheme == .dark }

    var cardBackground: Color {
        isDark ? Color(red: 0x1C / 255.0, green: 0x1D / 255.0, blue: 0x22 / 255.0) : .white
    }

    var subtleSurface: Color {
        isDark ? Color(red: 0x14 / 255.0, green: 0x15 / 255.0, blue: 0x19 / 255.0) : Color(red: 0xF4 / 255.0, green: 0xF5 / 255.0, blue: 0xF8 / 255.0)
    }

    var border: Color {
        isDark ? Color.white.opacity(0.08) : Color.black.opacity(0.09)
    }

    var inputBackground: Color {
        isDark ? Color(red: 0x13 / 255.0, green: 0x14 / 255.0, blue: 0x18 / 255.0) : .white
    }

    var inputBorder: Color {
        isDark ? Color.white.opacity(0.15) : Color.black.opacity(0.16)
    }

    var accent: Color {
        isDark ? Color(red: 0x95 / 255.0, green: 0xA2 / 255.0, blue: 0xFF / 255.0) : Color(red: 0x4C / 255.0, green: 0x54 / 255.0, blue: 0xD2 / 255.0)
    }

    var conflictTint: Color {
        isDark ? Color(red: 1.0, green: 0.68, blue: 0.30) : Color(red: 0xC8 / 255.0, green: 0x5A / 255.0, blue: 0x0A / 255.0)
    }

    var primaryText: Color {
        isDark ? Color.white.opacity(0.92) : Color(red: 0x1C / 255.0, green: 0x1E / 255.0, blue: 0x26 / 255.0)
    }

    var secondaryText: Color {
        isDark ? Color.white.opacity(0.60) : Color(red: 0x5E / 255.0, green: 0x64 / 255.0, blue: 0x72 / 255.0)
    }

    var hoverFill: Color {
        isDark ? Color.white.opacity(0.05) : Color.black.opacity(0.04)
    }
}

// MARK: - 1. Semantic History Search Section (For `prism://history` Top Slot)

/// Native natural-language semantic search bar & hit cards embedded at the top of `prism://history`.
@MainActor
public struct SemanticHistorySearchSection: View {
    private let store: LocalBrowsingMemoryStore
    private let onOpenURL: (String) -> Void
    private let onClearMemory: (() -> Void)?

    @ObservedObject private var localization = BrowserLocalization.shared
    @Environment(\.colorScheme) private var colorScheme

    @State private var queryText: String = ""
    @State private var searchHits: [LocalMemorySearchHit] = []
    @State private var hasExecutedSearch: Bool = false
    @State private var entryCount: Int = 0
    @State private var isConfirmingClear: Bool = false
    @State private var hoveredHitID: String?

    private var palette: MemoryPalette {
        MemoryPalette(colorScheme: colorScheme)
    }

    public init(
        store: LocalBrowsingMemoryStore = .shared,
        onOpenURL: @escaping (String) -> Void,
        onClearMemory: (() -> Void)? = nil
    ) {
        self.store = store
        self.onOpenURL = onOpenURL
        self.onClearMemory = onClearMemory
    }

    public var body: some View {
        let lang = localization.currentLanguage
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass.circle")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(palette.accent)

                Text(MemoryCopy.semanticTitle(lang))
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(palette.primaryText)

                Text(MemoryCopy.indexedCount(entryCount, lang))
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(palette.secondaryText)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(palette.subtleSurface)
                    .clipShape(Capsule())

                Spacer(minLength: 8)

                if entryCount > 0 {
                    if isConfirmingClear {
                        HStack(spacing: 6) {
                            Button(MemoryCopy.cancel(lang)) {
                                isConfirmingClear = false
                            }
                            .buttonStyle(.plain)
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(palette.secondaryText)

                            Button(MemoryCopy.confirmClear(lang)) {
                                _ = store.clearAllMemories()
                                onClearMemory?()
                                isConfirmingClear = false
                                searchHits = []
                                hasExecutedSearch = false
                                entryCount = store.totalEntryCount()
                            }
                            .buttonStyle(.plain)
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(Color.red)
                        }
                    } else {
                        Button(MemoryCopy.clearMemory(lang)) {
                            isConfirmingClear = true
                        }
                        .buttonStyle(.plain)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(palette.secondaryText)
                    }
                }
            }

            HStack(spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 12))
                        .foregroundStyle(palette.secondaryText)

                    NativeIMETextField(
                        MemoryCopy.placeholder(lang),
                        text: $queryText,
                        fontSize: 12.5,
                        autoFocus: false,
                        onSubmit: { runSearch() },
                        onCancel: { clearQuery() }
                    )
                    .frame(height: 22)

                    if !queryText.isEmpty {
                        Button {
                            clearQuery()
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 12))
                                .foregroundStyle(palette.secondaryText)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(palette.inputBackground)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .stroke(palette.inputBorder, lineWidth: 1)
                )

                Button {
                    NativeIMETextField.commitActiveIMEComposition()
                    runSearch()
                } label: {
                    Text(MemoryCopy.searchButton(lang))
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .background(palette.accent)
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
                .buttonStyle(.plain)
            }

            if hasExecutedSearch {
                if let timeLabel = searchHits.first?.parsedTimeRangeLabel {
                    HStack(spacing: 5) {
                        Image(systemName: "calendar")
                            .font(.system(size: 10.5))
                        Text(timeLabel)
                            .font(.system(size: 11, weight: .medium))
                    }
                    .foregroundStyle(palette.accent)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(palette.accent.opacity(0.14))
                    .clipShape(Capsule())
                }

                if searchHits.isEmpty {
                    Text(MemoryCopy.noMatches(lang))
                        .font(.system(size: 12))
                        .foregroundStyle(palette.secondaryText)
                        .padding(.vertical, 6)
                } else {
                    VStack(spacing: 0) {
                        ForEach(Array(searchHits.enumerated()), id: \.element.id) { index, hit in
                            if index > 0 {
                                Divider().opacity(0.35)
                            }
                            hitRow(hit, lang: lang)
                        }
                    }
                    .background(palette.subtleSurface)
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .stroke(palette.border, lineWidth: 1)
                    )
                }
            }
        }
        .padding(14)
        .background(palette.cardBackground)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(palette.border, lineWidth: 1)
        )
        .clipped()
        .onAppear {
            entryCount = store.totalEntryCount()
        }
        .onReceive(NotificationCenter.default.publisher(for: LocalBrowsingMemoryBroadcast.didChangeNotification)) { _ in
            entryCount = store.totalEntryCount()
            if hasExecutedSearch && !queryText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                searchHits = store.semanticSearch(query: queryText, limit: 8)
            }
        }
    }

    private func hitRow(_ hit: LocalMemorySearchHit, lang: PrismLanguage) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Button {
                onOpenURL(hit.entry.url)
            } label: {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text(hit.entry.title)
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(palette.primaryText)
                            .lineLimit(1)
                            .truncationMode(.tail)

                        Spacer(minLength: 4)

                        Text(Self.formatRelativeDate(hit.entry.visitedAt, locale: lang.locale))
                            .font(.system(size: 10.5))
                            .foregroundStyle(palette.secondaryText)
                            .lineLimit(1)
                    }

                    Text(hit.matchedSnippet)
                        .font(.system(size: 11.5))
                        .foregroundStyle(palette.secondaryText)
                        .lineLimit(2)
                        .truncationMode(.tail)

                    Text(hit.entry.origin)
                        .font(.system(size: 10.5))
                        .foregroundStyle(palette.accent.opacity(0.9))
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Button {
                _ = store.deleteMemory(id: hit.entry.id)
                searchHits.removeAll { $0.id == hit.id }
                entryCount = store.totalEntryCount()
            } label: {
                Image(systemName: "trash")
                    .font(.system(size: 11))
                    .foregroundStyle(palette.secondaryText)
                    .frame(width: 22, height: 22)
            }
            .buttonStyle(.plain)
            .help(MemoryCopy.deleteEntryHelp(lang))
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(hoveredHitID == hit.id ? palette.hoverFill : Color.clear)
        .onHover { hovering in
            hoveredHitID = hovering ? hit.id : nil
        }
    }

    private func runSearch() {
        let trimmed = queryText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            clearQuery()
            return
        }
        hasExecutedSearch = true
        searchHits = store.semanticSearch(query: trimmed, limit: 8)
    }

    private func clearQuery() {
        queryText = ""
        searchHits = []
        hasExecutedSearch = false
    }

    private static func formatRelativeDate(_ date: Date, locale: Locale) -> String {
        let formatter = RelativeDateTimeFormatter()
        formatter.locale = locale
        formatter.unitsStyle = .short
        return formatter.localizedString(for: date, relativeTo: Date())
    }
}

// MARK: - 2. Related & Conflicting Memory Banner Card (For Ora AI Sidebar Top Slot)

/// Compact collapsible banner surfaced at the top of the Ora AI sidebar when the active page
/// matches related past readings or contains conflicting figures/stances.
@MainActor
public struct RelatedMemoryBannerCard: View {
    public let hints: [LocalMemoryRelationHint]
    public let onOpenURL: (String) -> Void
    public let onDismiss: (() -> Void)?

    @ObservedObject private var localization = BrowserLocalization.shared
    @Environment(\.colorScheme) private var colorScheme
    @State private var isExpanded: Bool = true

    private var palette: MemoryPalette {
        MemoryPalette(colorScheme: colorScheme)
    }

    private var hasConflict: Bool {
        hints.contains { $0.relationType == .contradicts }
    }

    public init(
        hints: [LocalMemoryRelationHint],
        onOpenURL: @escaping (String) -> Void,
        onDismiss: (() -> Void)? = nil
    ) {
        self.hints = hints
        self.onOpenURL = onOpenURL
        self.onDismiss = onDismiss
    }

    public var body: some View {
        if hints.isEmpty {
            EmptyView()
        } else {
            let lang = localization.currentLanguage
            let tint = hasConflict ? palette.conflictTint : palette.accent

            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Button {
                        withAnimation(.easeInOut(duration: 0.14)) {
                            isExpanded.toggle()
                        }
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: hasConflict ? "exclamationmark.triangle.fill" : "link.circle.fill")
                                .font(.system(size: 11.5))
                                .foregroundStyle(tint)

                            Text(MemoryCopy.bannerTitle(hasConflict: hasConflict, count: hints.count, lang))
                                .font(.system(size: 11.5, weight: .semibold))
                                .foregroundStyle(palette.primaryText)
                                .lineLimit(1)
                                .truncationMode(.tail)

                            Spacer(minLength: 4)

                            Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(palette.secondaryText)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    if let onDismiss {
                        Button {
                            onDismiss()
                        } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 9.5, weight: .semibold))
                                .foregroundStyle(palette.secondaryText)
                                .frame(width: 18, height: 18)
                        }
                        .buttonStyle(.plain)
                    }
                }

                if isExpanded {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(hints.prefix(3)) { hint in
                            hintCard(hint, lang: lang)
                        }
                    }
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(tint.opacity(palette.isDark ? 0.10 : 0.08))
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .stroke(tint.opacity(0.28), lineWidth: 1)
            )
            .clipped()
        }
    }

    private func hintCard(_ hint: LocalMemoryRelationHint, lang: PrismLanguage) -> some View {
        let isConflict = hint.relationType == .contradicts
        let badgeTint = isConflict ? palette.conflictTint : palette.accent

        return Button {
            onOpenURL(hint.targetEntry.url)
        } label: {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(isConflict ? MemoryCopy.conflictBadge(lang) : MemoryCopy.relatedBadge(lang))
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(badgeTint)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(badgeTint.opacity(0.15))
                        .clipShape(Capsule())

                    Text(hint.targetEntry.title)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(palette.primaryText)
                        .lineLimit(1)
                        .truncationMode(.tail)

                    Spacer(minLength: 4)

                    Text(MemoryCopy.openArticle(lang))
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(palette.accent)
                }

                Text(hint.rationale)
                    .font(.system(size: 11))
                    .foregroundStyle(palette.secondaryText)
                    .lineLimit(2)
                    .truncationMode(.tail)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(palette.cardBackground.opacity(0.88))
            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
