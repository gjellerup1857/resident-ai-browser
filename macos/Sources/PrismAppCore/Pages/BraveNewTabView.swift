import AppKit
import SwiftUI

/// Pure native SwiftUI Brave-style New Tab Dashboard (`prism://newtab`).
/// Zero WebView and strictly free of non-Prism promotions.
@MainActor
public struct BraveNewTabView: View {
    public let defaultSearchEngine: SearchEnginePreference
    public let totalBlockedCount: Int
    public let recentBookmarks: [ImportedBookmark]
    public let showStatsCard: Bool
    public let showQuickAccessCard: Bool
    public let useAuroraBackground: Bool
    public let onSubmitSearch: (String) -> Void
    public let onOpenURL: (String) -> Void
    public let onOpenSettings: () -> Void
    public let onOpenImport: () -> Void

    @ObservedObject private var localization = BrowserLocalization.shared
    @ObservedObject private var typographyScale = BrowserInterfaceTypographyScale.shared
    @State private var searchText: String = ""
    @FocusState private var isSearchFocused: Bool
    @State private var isSettingsButtonHovered: Bool = false

    public init(
        defaultSearchEngine: SearchEnginePreference = .google,
        totalBlockedCount: Int = 0,
        recentBookmarks: [ImportedBookmark] = [],
        showStatsCard: Bool = true,
        showQuickAccessCard: Bool = true,
        useAuroraBackground: Bool = true,
        onSubmitSearch: @escaping (String) -> Void,
        onOpenURL: @escaping (String) -> Void,
        onOpenSettings: @escaping () -> Void,
        onOpenImport: @escaping () -> Void
    ) {
        self.defaultSearchEngine = defaultSearchEngine
        self.totalBlockedCount = max(0, totalBlockedCount)
        self.recentBookmarks = recentBookmarks
        self.showStatsCard = showStatsCard
        self.showQuickAccessCard = showQuickAccessCard
        self.useAuroraBackground = useAuroraBackground
        self.onSubmitSearch = onSubmitSearch
        self.onOpenURL = onOpenURL
        self.onOpenSettings = onOpenSettings
        self.onOpenImport = onOpenImport
    }

    public var body: some View {
        GeometryReader { proxy in
            ZStack {
                if useAuroraBackground {
                    coastalAuroraBackdrop
                } else {
                    Color(hex: 0x17181C)
                        .ignoresSafeArea()
                }

                VStack(spacing: 0) {
                    // Top-right settings gear button
                    HStack {
                        Spacer()
                        Button(action: onOpenSettings) {
                            Image(systemName: "gearshape")
                                .font(.system(size: 17, weight: .medium))
                                .foregroundStyle(Color.white.opacity(isSettingsButtonHovered ? 1.0 : 0.84))
                                .frame(width: 34, height: 34)
                                .background(
                                    Circle()
                                        .fill(Color.white.opacity(isSettingsButtonHovered ? 0.16 : 0.0))
                                )
                                .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .help(localization.t("newtab.open_settings"))
                        .onHover { hovering in
                            isSettingsButtonHovered = hovering
                        }
                    }
                    .padding(.top, 18)
                    .padding(.trailing, 20)

                    // Centered search bar positioned around upper third
                    Spacer()
                        .frame(height: max(36, min(140, proxy.size.height * 0.14)))

                    centerSearchBar(maxAvailableWidth: proxy.size.width)

                    Spacer(minLength: 28)

                    // Bottom mirrored frosted-glass cards (Stats + Top Sites)
                    if showStatsCard || showQuickAccessCard {
                        bottomDashboardRow(availableWidth: proxy.size.width)
                            .padding(.horizontal, 24)
                            .padding(.bottom, 24)
                    }
                }
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
        }
        .prismDynamicTypography(typographyScale)
        .frame(minWidth: 520, minHeight: 360)
    }

    // MARK: - Zero-Network Deep Coastal / Aurora Backdrop

    private var coastalAuroraBackdrop: some View {
        ZStack {
            LinearGradient(
                stops: [
                    .init(color: Color(hex: 0x0F2A38), location: 0.0),
                    .init(color: Color(hex: 0x1B4D5C), location: 0.48),
                    .init(color: Color(hex: 0x161B22), location: 1.0),
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )

            RadialGradient(
                colors: [
                    Color(hex: 0x2FA7A4).opacity(0.38),
                    Color(hex: 0x1B4D5C).opacity(0.14),
                    Color.clear,
                ],
                center: UnitPoint(x: 0.86, y: 0.62),
                startRadius: 20,
                endRadius: 520
            )

            RadialGradient(
                colors: [
                    Color(hex: 0x1E3A47).opacity(0.50),
                    Color(hex: 0x121A22).opacity(0.28),
                    Color.clear,
                ],
                center: UnitPoint(x: 0.18, y: 0.28),
                startRadius: 10,
                endRadius: 460
            )

            LinearGradient(
                colors: [
                    Color.clear,
                    Color.white.opacity(0.05),
                    Color.clear,
                ],
                startPoint: UnitPoint(x: 0.35, y: 0.0),
                endPoint: UnitPoint(x: 0.65, y: 1.0)
            )
            .blendMode(.screen)

            LinearGradient(
                colors: [
                    Color.clear,
                    Color.black.opacity(0.32),
                ],
                startPoint: .center,
                endPoint: .bottom
            )
        }
        .ignoresSafeArea()
    }

    // MARK: - Centered Rounded Search Bar (440pt x 44pt)

    private func centerSearchBar(maxAvailableWidth: CGFloat) -> some View {
        let barWidth = min(440, max(280, maxAvailableWidth - 48))
        return HStack(spacing: 11) {
            NewTabShieldIcon(size: 20)

            TextField(localization.t("newtab.search_placeholder"), text: $searchText)
                .textFieldStyle(.plain)
                .font(typographyScale.font(size: 14))
                .foregroundStyle(Color.white.opacity(0.94))
                .focused($isSearchFocused)
                .onSubmit {
                    submitCurrentSearch()
                }

            if !searchText.isEmpty {
                Button {
                    searchText = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 14))
                        .foregroundStyle(Color.white.opacity(0.45))
                }
                .buttonStyle(.plain)
            } else {
                Text(defaultSearchEngine.displayName)
                    .font(typographyScale.font(size: 11, weight: .medium))
                    .foregroundStyle(Color.white.opacity(0.42))
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(Color.white.opacity(0.07))
                    .clipShape(Capsule())
            }
        }
        .padding(.horizontal, 14)
        .frame(width: barWidth, height: max(44, typographyScale.scaled(44)))
        .background(Color(hex: 0x1C1E22).opacity(0.94))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(
                    isSearchFocused ? Color(hex: 0x95A2FF).opacity(0.72) : Color.white.opacity(0.18),
                    lineWidth: 1
                )
        )
        .shadow(color: Color.black.opacity(0.36), radius: 18, x: 0, y: 8)
    }

    private func submitCurrentSearch() {
        let trimmed = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        onSubmitSearch(trimmed)
    }

    // MARK: - Bottom Cards Row (Stats + Top Sites)

    @ViewBuilder
    private func bottomDashboardRow(availableWidth: CGFloat) -> some View {
        if showStatsCard && showQuickAccessCard {
            if availableWidth >= 960 {
                HStack(alignment: .bottom, spacing: 20) {
                    statsCard
                        .frame(width: 460)
                    Spacer(minLength: 16)
                    quickAccessCard
                        .frame(width: 440)
                }
            } else {
                HStack(alignment: .bottom, spacing: 16) {
                    statsCard
                        .frame(maxWidth: 460)
                    quickAccessCard
                        .frame(maxWidth: 440)
                }
            }
        } else if showStatsCard {
            HStack(alignment: .bottom) {
                statsCard
                    .frame(maxWidth: 460)
                Spacer(minLength: 0)
            }
        } else if showQuickAccessCard {
            HStack(alignment: .bottom) {
                Spacer(minLength: 0)
                quickAccessCard
                    .frame(maxWidth: 440)
            }
        }
    }

    // MARK: - Bottom-Left Frosted-Glass Stats Card

    private var statsCard: some View {
        let bandwidth = Self.bandwidthSavedDisplay(blockedCount: totalBlockedCount)
        let timeSaved = Self.timeSavedDisplay(
            blockedCount: totalBlockedCount,
            language: localization.currentLanguage
        )

        return VStack(alignment: .leading, spacing: 18) {
            Text(localization.t("newtab.stats.title"))
                .font(typographyScale.font(size: 13, weight: .semibold))
                .foregroundStyle(Color.white.opacity(0.92))

            HStack(alignment: .top, spacing: 24) {
                statMetricColumn(
                    value: Self.formattedBlockedCount(totalBlockedCount),
                    unit: nil,
                    label: localization.t("newtab.stats.trackers_blocked"),
                    accentColor: Color(hex: 0xFF6B35)
                )

                statMetricColumn(
                    value: bandwidth.value,
                    unit: bandwidth.unit,
                    label: localization.t("newtab.stats.bandwidth_saved"),
                    accentColor: Color(hex: 0x95A2FF)
                )

                statMetricColumn(
                    value: timeSaved.value,
                    unit: timeSaved.unit,
                    label: localization.t("newtab.stats.time_saved"),
                    accentColor: Color.white
                )
            }
        }
        .padding(.horizontal, 22)
        .padding(.vertical, 20)
        .frame(minHeight: 142, alignment: .topLeading)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(frostedCardBackground)
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(Color.white.opacity(0.14), lineWidth: 1)
        )
        .shadow(color: Color.black.opacity(0.28), radius: 18, x: 0, y: 8)
    }

    private func statMetricColumn(
        value: String,
        unit: String?,
        label: String,
        accentColor: Color
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(value)
                    .font(typographyScale.font(size: 26, weight: .semibold).monospacedDigit())
                    .foregroundStyle(accentColor)
                    .lineLimit(1)
                    .minimumScaleFactor(0.70)

                if let unit {
                    Text(unit)
                        .font(typographyScale.font(size: 13, weight: .semibold))
                        .foregroundStyle(accentColor.opacity(0.92))
                }
            }

            Text(label)
                .font(typographyScale.font(size: 12))
                .foregroundStyle(Color.white.opacity(0.76))
                .lineLimit(2)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: - Bottom-Right Frosted-Glass Top Sites Card

    private var quickAccessCard: some View {
        let topBookmarks = Array(recentBookmarks.prefix(4))

        return VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text(localization.t("newtab.quick_access.title"))
                    .font(typographyScale.font(size: 13, weight: .semibold))
                    .foregroundStyle(Color.white.opacity(0.92))

                Spacer()

                if !topBookmarks.isEmpty {
                    Button(localization.t("newtab.quick_access.import"), action: onOpenImport)
                        .buttonStyle(.plain)
                        .font(typographyScale.font(size: 11.5, weight: .medium))
                        .foregroundStyle(Color(hex: 0x95A2FF))
                }
            }

            if topBookmarks.isEmpty {
                VStack(alignment: .leading, spacing: 12) {
                    Text(localization.t("newtab.quick_access.empty"))
                        .font(typographyScale.font(size: 12.5))
                        .foregroundStyle(Color.white.opacity(0.68))

                    Button(action: onOpenImport) {
                        HStack(spacing: 6) {
                            Image(systemName: "square.and.arrow.down")
                                .font(.system(size: 12, weight: .semibold))
                            Text(localization.t("newtab.quick_access.import"))
                                .font(typographyScale.font(size: 12.5, weight: .semibold))
                                .lineLimit(1)
                        }
                        .foregroundStyle(Color(hex: 0x14151A))
                        .padding(.horizontal, 14)
                        .frame(minHeight: max(30, typographyScale.scaled(30)))
                        .background(Capsule().fill(Color.white.opacity(0.92)))
                        .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                }
            } else {
                LazyVGrid(
                    columns: [
                        GridItem(.flexible(), spacing: 10),
                        GridItem(.flexible(), spacing: 10),
                    ],
                    spacing: 10
                ) {
                    ForEach(Array(topBookmarks.enumerated()), id: \.offset) { _, bookmark in
                        QuickAccessBookmarkTile(bookmark: bookmark) {
                            onOpenURL(bookmark.url)
                        }
                    }
                }
            }
        }
        .padding(.horizontal, 22)
        .padding(.vertical, 20)
        .frame(minHeight: 142, alignment: .topLeading)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(frostedCardBackground)
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(Color.white.opacity(0.14), lineWidth: 1)
        )
        .shadow(color: Color.black.opacity(0.28), radius: 18, x: 0, y: 8)
    }

    private var frostedCardBackground: some View {
        ZStack {
            Rectangle()
                .fill(.ultraThinMaterial)
            Color(hex: 0x15171C).opacity(0.68)
        }
    }

    // MARK: - Formatting Helpers

    public static func formattedBlockedCount(_ count: Int) -> String {
        let safe = max(0, count)
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        return formatter.string(from: NSNumber(value: safe)) ?? "\(safe)"
    }

    public static func bandwidthSavedDisplay(blockedCount: Int) -> (value: String, unit: String) {
        let totalKB = max(0, blockedCount) * 42
        if totalKB >= 1024 * 1024 {
            let gb = Double(totalKB) / (1024.0 * 1024.0)
            return (String(format: "%.1f", gb), "GB")
        }
        if totalKB >= 1024 {
            let mb = Double(totalKB) / 1024.0
            return (String(format: "%.1f", mb), "MB")
        }
        return ("\(totalKB)", "KB")
    }

    public static func timeSavedDisplay(blockedCount: Int) -> (value: String, unit: String) {
        timeSavedDisplay(blockedCount: blockedCount, language: PrismL10n.currentLanguage)
    }

    public static func timeSavedDisplay(
        blockedCount: Int,
        language: PrismLanguage
    ) -> (value: String, unit: String) {
        let secondsUnit = PrismL10n.t("unit.seconds", language: language)
        let minutesUnit = PrismL10n.t("unit.minutes", language: language)

        let totalMs = max(0, blockedCount) * 50
        if totalMs == 0 {
            return ("0", secondsUnit)
        }
        if totalMs >= 60_000 {
            let minutes = Double(totalMs) / 60_000.0
            return (String(format: "%.1f", minutes), minutesUnit)
        }
        let seconds = Double(totalMs) / 1000.0
        if seconds >= 10 {
            return ("\(Int(seconds.rounded()))", secondsUnit)
        }
        return (String(format: "%.1f", seconds), secondsUnit)
    }
}

private struct NewTabShieldIcon: View {
    let size: CGFloat

    var body: some View {
        ZStack {
            Image(systemName: "shield.fill")
                .font(.system(size: size, weight: .bold))
                .foregroundStyle(
                    LinearGradient(
                        colors: [
                            Color(hex: 0xFF5522),
                            Color(hex: 0xE62E2D),
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )
            Image(systemName: "sparkle")
                .font(.system(size: size * 0.42, weight: .bold))
                .foregroundStyle(.white)
        }
        .frame(width: size, height: size)
    }
}

@MainActor
private struct QuickAccessBookmarkTile: View {
    let bookmark: ImportedBookmark
    let action: () -> Void

    @Environment(\.prismTypographyMetrics) private var typography
    @State private var isHovered = false
    @StateObject private var favicon = SiteFaviconBox()

    private var displayTitle: String {
        let trimmed = bookmark.title.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? AddressBarInputResolver.displayTitle(for: bookmark.url) : trimmed
    }

    private var hostSubtitle: String {
        URL(string: bookmark.url)?.host ?? bookmark.url
    }

    private var monogram: String {
        let source = displayTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        return source.first.map { String($0).uppercased() } ?? "P"
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                ZStack {
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(Color(hex: 0x95A2FF).opacity(0.22))
                        .frame(width: 28, height: 28)

                    if let resolvedImage = favicon.image {
                        Image(nsImage: resolvedImage)
                            .resizable()
                            .interpolation(.high)
                            .scaledToFit()
                            .frame(width: 16, height: 16)
                            .clipShape(RoundedRectangle(cornerRadius: 3, style: .continuous))
                    } else {
                        Text(monogram)
                            .font(.system(size: 12.5, weight: .bold))
                            .foregroundStyle(Color(hex: 0x95A2FF))
                    }
                }

                VStack(alignment: .leading, spacing: 1) {
                    Text(displayTitle)
                        .font(typography.font(size: 12.5, weight: .medium))
                        .foregroundStyle(Color.white.opacity(0.92))
                        .lineLimit(1)
                    Text(hostSubtitle)
                        .font(typography.font(size: 10.5))
                        .foregroundStyle(Color.white.opacity(0.54))
                        .lineLimit(1)
                }

                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color.white.opacity(isHovered ? 0.14 : 0.07))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .stroke(Color.white.opacity(isHovered ? 0.24 : 0.10), lineWidth: 1)
            )
            .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            isHovered = hovering
        }
        .onAppear {
            favicon.load(pageURL: bookmark.url)
        }
        .onChange(of: bookmark.url) { _, newURL in
            favicon.load(pageURL: newURL)
        }
    }
}

private extension Color {
    init(hex: UInt32, alpha: Double = 1.0) {
        let r = Double((hex >> 16) & 0xFF) / 255.0
        let g = Double((hex >> 8) & 0xFF) / 255.0
        let b = Double(hex & 0xFF) / 255.0
        self.init(.sRGB, red: r, green: g, blue: b, opacity: alpha)
    }
}
