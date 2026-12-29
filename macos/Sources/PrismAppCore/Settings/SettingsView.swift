import AppKit
import PrismCoreBindings
import PrismCoreService
import PrismSecurity
import SwiftUI

/// Pure native SwiftUI Settings page (`prism://settings/...` and `Cmd+,`).
/// Supports both in-tab hosting and standalone presentation via `SettingsWindowController`.
public struct SettingsView: View {
    @ObservedObject private var viewModel: SettingsViewModel
    @ObservedObject private var typographyScale = BrowserInterfaceTypographyScale.shared
    @Environment(\.colorScheme) private var colorScheme
    @FocusState private var isSearchFocused: Bool

    @State private var isManageSearchEnginesExpanded: Bool = false
    @State private var draftProfileName: String = ""
    @State private var draftHomeCustomURL: String = ""
    @State private var newPasswordOrigin: String = ""
    @State private var newPasswordUsername: String = ""
    @State private var newPasswordSecret: String = ""
    @State private var isAddAddressExpanded: Bool = false
    @State private var addressFullName: String = ""
    @State private var addressStreet: String = ""
    @State private var addressCity: String = ""
    @State private var addressPostalCode: String = ""
    @State private var addressPhone: String = ""
    @State private var addressEmail: String = ""
    @State private var isAddPaymentExpanded: Bool = false
    @State private var paymentCardNickname: String = ""
    @State private var paymentCardholderName: String = ""
    @State private var paymentCardNumber: String = ""
    @State private var paymentExpiryMonth: String = ""
    @State private var paymentExpiryYear: String = ""
    @State private var paymentSecurityCode: String = ""
    @State private var isResetConfirmationVisible: Bool = false
    @State private var expandedExtensionIDs: Set<String> = []

    // Transient inline button feedback flags (auto-cleared after 1.5s; never persistent banners)
    @State private var savedProfileNameRecently: Bool = false
    @State private var savedHomeURLRecently: Bool = false
    @State private var clearedBrowsingDataRecently: Bool = false
    @State private var copiedPasswordID: String?
    @State private var copiedMcpConfigRecently: Bool = false
    @State private var copiedCodexTomlRecently: Bool = false
    @State private var copiedRemoteMcpUrlRecently: Bool = false
    @State private var installedMcpConfigRecently: Bool = false
    @State private var savedOllamaRecently: Bool = false
    @State private var importedProfileIDRecently: String?

    public var onTabSelected: ((SettingsTab) -> Void)?
    public var onAutofillSubpageSelected: ((AutofillSubpage) -> Void)?
    /// Optional integration slot for embedding `OraAISettingsView` inside the `Ora AI` section.
    public var oraAISettingsContent: (() -> AnyView)?
    /// Optional integration slot for embedding external extension manager items in `擴充功能`.
    public var extensionsSettingsContent: (() -> AnyView)?
    /// Optional integration slot for embedding multi-profile management controls in `開始使用`.
    public var profilesManagementContent: (() -> AnyView)?

    private static let headerHeight: CGFloat = 68
    private static let sidebarWidth: CGFloat = 248
    private static let contentMaxWidth: CGFloat = 680
    private static let horizontalContentPadding: CGFloat = 28

    // Group 1: Core Browser Settings (7 tabs)
    private static let coreBrowserTabs: [SettingsTab] = [
        .migration,
        .appearance,
        .content,
        .shields,
        .security,
        .searchEngine,
        .extensions,
    ]

    // Group 2: Advanced & System Settings (5 tabs)
    private static let advancedSystemTabs: [SettingsTab] = [
        .autofill,
        .languages,
        .downloads,
        .accessibility,
        .system,
    ]

    // Group 3: Project Prism AI & Local MCP (3 tabs)
    private static let prismAiMcpTabs: [SettingsTab] = [
        .oraAI,
        .aiEngines,
        .localMcp,
    ]

    private var theme: BraveNalaTheme {
        BraveNalaTheme(colorScheme: colorScheme)
    }

    private var trimmedSearchQuery: String {
        viewModel.searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var isSearching: Bool {
        !trimmedSearchQuery.isEmpty
    }

    public init(
        viewModel: SettingsViewModel,
        onTabSelected: ((SettingsTab) -> Void)? = nil,
        onAutofillSubpageSelected: ((AutofillSubpage) -> Void)? = nil,
        oraAISettingsContent: (() -> AnyView)? = nil,
        extensionsSettingsContent: (() -> AnyView)? = nil,
        profilesManagementContent: (() -> AnyView)? = nil
    ) {
        self.viewModel = viewModel
        self.onTabSelected = onTabSelected
        self.onAutofillSubpageSelected = onAutofillSubpageSelected
        self.oraAISettingsContent = oraAISettingsContent
        self.extensionsSettingsContent = extensionsSettingsContent
        self.profilesManagementContent = profilesManagementContent
    }

    public var body: some View {
        VStack(spacing: 0) {
            unifiedTopHeader

            HStack(spacing: 0) {
                leftNavigationSidebar
                    .frame(width: Self.sidebarWidth)

                rightEmbeddedCanvas
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(theme.outerBackground)
        .prismDynamicTypography(typographyScale)
        .frame(
            minWidth: SettingsWindowController.minimumContentSize.width,
            minHeight: SettingsWindowController.minimumContentSize.height
        )
        .onAppear {
            draftProfileName = viewModel.profileDisplayName
            draftHomeCustomURL = viewModel.homeButtonCustomURL
            if let focusedID = viewModel.focusedExtensionID {
                expandedExtensionIDs.insert(focusedID)
            }
        }
        .onChange(of: viewModel.profileDisplayName) { _, newValue in
            if draftProfileName != newValue {
                draftProfileName = newValue
            }
        }
        .onChange(of: viewModel.focusedExtensionID) { _, newValue in
            if let newValue {
                expandedExtensionIDs.insert(newValue)
            }
        }
        .onChange(of: viewModel.selectedTab) { _, newTab in
            onTabSelected?(newTab)
        }
        .onChange(of: viewModel.autofillSubpage) { _, newSubpage in
            if viewModel.selectedTab == .autofill {
                onAutofillSubpageSelected?(newSubpage)
            }
        }
        .onDisappear {
            viewModel.hideAllRevealedPasswords()
            viewModel.hideAllRevealedPaymentCards()
        }
    }

    // MARK: - Transient Inline Button Confirmation Helper

    private func triggerBriefFlag(_ setter: @escaping @MainActor (Bool) -> Void) {
        setter(true)
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            setter(false)
        }
    }

    // MARK: - Unified Top Header Bar (68pt)

    private var unifiedTopHeader: some View {
        HStack(spacing: 0) {
            HStack(spacing: 10) {
                BraveBrandShieldIcon(size: 22)

                Text("設定")
                    .font(typographyScale.font(size: 20, weight: .bold))
                    .foregroundStyle(theme.primaryText)
                    .lineLimit(1)

                Spacer(minLength: 0)
            }
            .padding(.leading, 22)
            .frame(width: Self.sidebarWidth, height: Self.headerHeight)

            HStack(spacing: 0) {
                searchBarField
                    .frame(maxWidth: Self.contentMaxWidth)
            }
            .padding(.horizontal, Self.horizontalContentPadding)
            .frame(maxWidth: .infinity, alignment: .center)
            .frame(height: Self.headerHeight)
        }
        .background(theme.outerBackground)
    }

    private var searchBarField: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 15, weight: .regular))
                .foregroundStyle(theme.secondaryText)

            TextField("搜尋設定", text: $viewModel.searchQuery)
                .textFieldStyle(.plain)
                .font(typographyScale.font(size: 14))
                .foregroundStyle(theme.primaryText)
                .focused($isSearchFocused)

            if !viewModel.searchQuery.isEmpty {
                Button {
                    viewModel.clearSearch()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 14))
                        .foregroundStyle(theme.secondaryText)
                }
                .buttonStyle(.plain)
                .help("清除搜尋")
            }
        }
        .padding(.horizontal, 14)
        .frame(height: max(42, typographyScale.scaled(42)))
        .background(theme.searchFieldBackground)
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(
                    isSearchFocused ? theme.searchFocusCoral : theme.searchFieldBorder,
                    lineWidth: isSearchFocused ? 1.5 : 1
                )
        )
    }

    // MARK: - Left Navigation Sidebar (248pt, 3 Groups, 15 Tabs)

    private var leftNavigationSidebar: some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(alignment: .leading, spacing: 2) {
                ForEach(Self.coreBrowserTabs) { tab in
                    BraveNalaSidebarRow(
                        tab: tab,
                        isSelected: !isSearching && viewModel.selectedTab == tab,
                        showRelaxedBadge: tab == .security && viewModel.isGuardRelaxed,
                        theme: theme
                    ) {
                        selectTab(tab)
                    }
                }

                Rectangle()
                    .fill(theme.sidebarDivider)
                    .frame(height: 1)
                    .padding(.vertical, 10)

                ForEach(Self.advancedSystemTabs) { tab in
                    BraveNalaSidebarRow(
                        tab: tab,
                        isSelected: !isSearching && viewModel.selectedTab == tab,
                        showRelaxedBadge: false,
                        theme: theme
                    ) {
                        selectTab(tab)
                    }
                }

                Rectangle()
                    .fill(theme.sidebarDivider)
                    .frame(height: 1)
                    .padding(.vertical, 10)

                ForEach(Self.prismAiMcpTabs) { tab in
                    BraveNalaSidebarRow(
                        tab: tab,
                        isSelected: !isSearching && viewModel.selectedTab == tab,
                        showRelaxedBadge: false,
                        theme: theme
                    ) {
                        selectTab(tab)
                    }
                }
            }
            .padding(.top, 6)
            .padding(.bottom, 24)
        }
        .frame(maxHeight: .infinity)
        .background(theme.outerBackground)
    }

    private func selectTab(_ tab: SettingsTab) {
        if viewModel.selectedTab == .autofill && tab != .autofill {
            viewModel.hideAllRevealedPasswords()
            viewModel.hideAllRevealedPaymentCards()
        }
        if tab == .autofill {
            viewModel.autofillSubpage = .overview
        }
        viewModel.selectedTab = tab
        viewModel.clearSearch()
        onTabSelected?(tab)
    }

    // MARK: - Right Embedded Rounded Canvas (`topLeadingRadius: 16`)

    private var rightEmbeddedCanvas: some View {
        ScrollView(.vertical, showsIndicators: true) {
            VStack(alignment: .leading, spacing: 18) {
                if isSearching {
                    searchResultsHeader
                    searchResultsContent
                } else {
                    if !(viewModel.selectedTab == .autofill && viewModel.autofillSubpage != .overview) {
                        Text(viewModel.selectedTab.title)
                            .font(typographyScale.font(size: 17, weight: .bold))
                            .foregroundStyle(theme.primaryText)
                    }

                    switch viewModel.selectedTab {
                    case .migration:
                        migrationSection
                    case .appearance:
                        appearanceSection
                    case .content:
                        contentSection
                    case .shields:
                        shieldsSection
                    case .security:
                        securitySection
                    case .searchEngine:
                        searchEngineSection
                    case .extensions:
                        extensionsSection
                    case .autofill:
                        autofillSection
                    case .languages:
                        languagesSection
                    case .downloads:
                        downloadsSection
                    case .accessibility:
                        accessibilitySection
                    case .system:
                        systemSection
                    case .oraAI:
                        oraAISection
                    case .aiEngines:
                        aiEnginesSection
                    case .localMcp:
                        localMcpSection
                    }
                }
            }
            .frame(maxWidth: Self.contentMaxWidth, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .center)
            .padding(.horizontal, Self.horizontalContentPadding)
            .padding(.top, 24)
            .padding(.bottom, 36)
        }
        .background(theme.contentCanvasBackground)
        .clipShape(
            UnevenRoundedRectangle(
                topLeadingRadius: 16,
                bottomLeadingRadius: 0,
                bottomTrailingRadius: 0,
                topTrailingRadius: 0,
                style: .continuous
            )
        )
    }

    // MARK: - Live Search Results

    private var searchResultsHeader: some View {
        HStack(spacing: 10) {
            Text("搜尋結果")
                .font(typographyScale.font(size: 17, weight: .bold))
                .foregroundStyle(theme.primaryText)

            Text("\(viewModel.filteredSearchItems.count) 項")
                .font(typographyScale.font(size: 11.5, weight: .medium))
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(theme.accentPeriwinkle.opacity(0.16))
                .foregroundStyle(theme.accentPeriwinkle)
                .clipShape(Capsule())
        }
    }

    private var searchResultsContent: some View {
        let results = viewModel.filteredSearchItems
        return VStack(alignment: .leading, spacing: 14) {
            if results.isEmpty {
                BraveNalaCard(theme: theme) {
                    VStack(spacing: 12) {
                        Image(systemName: "magnifyingglass")
                            .font(.system(size: 26, weight: .light))
                            .foregroundStyle(theme.secondaryText)

                        Text("找不到「\(trimmedSearchQuery)」的相關設定")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(theme.primaryText)

                        BraveNalaOutlineButton(title: "清除搜尋", theme: theme) {
                            viewModel.clearSearch()
                        }
                        .padding(.top, 4)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 30)
                    .padding(.horizontal, 20)
                }
            } else {
                BraveNalaCard(theme: theme) {
                    VStack(spacing: 0) {
                        ForEach(Array(results.enumerated()), id: \.element.id) { index, item in
                            if index > 0 {
                                BraveNalaRowDivider(theme: theme)
                            }
                            HStack(alignment: .center, spacing: 14) {
                                VStack(alignment: .leading, spacing: 4) {
                                    HStack(spacing: 6) {
                                        Image(systemName: item.section.symbolName)
                                            .font(.system(size: 11, weight: .semibold))
                                        Text(item.section.title)
                                            .font(.system(size: 11, weight: .semibold))
                                    }
                                    .foregroundStyle(theme.accentPeriwinkle)

                                    Text(item.title)
                                        .font(.system(size: 14, weight: .medium))
                                        .foregroundStyle(theme.primaryText)

                                    Text(item.subtitle)
                                        .font(.system(size: 12.5))
                                        .foregroundStyle(theme.secondaryText)
                                        .fixedSize(horizontal: false, vertical: true)
                                }

                                Spacer(minLength: 10)

                                BraveNalaOutlineButton(title: "前往", theme: theme) {
                                    viewModel.selectSearchResult(item)
                                    onTabSelected?(item.section)
                                }
                            }
                            .padding(.horizontal, 20)
                            .padding(.vertical, 14)
                        }
                    }
                }
            }
        }
    }

    // MARK: - Section 1: 開始使用 (.migration)

    private var migrationSection: some View {
        VStack(alignment: .leading, spacing: 16) {
            if let safariError = viewModel.activeSafariPermissionError {
                BraveNalaDismissibleAlertBanner(
                    kind: .warning,
                    title: "無法讀取 Safari 資料",
                    message: safariError,
                    theme: theme
                ) {
                    viewModel.dismissSafariPermissionError()
                }
            }
            if let error = viewModel.migrationErrorMessage {
                BraveNalaDismissibleAlertBanner(
                    kind: .error,
                    message: error,
                    theme: theme
                ) {
                    viewModel.dismissMigrationError()
                }
            }

            // Card 1: Profile name, accent color & multi-profile management slot
            BraveNalaCard(theme: theme) {
                VStack(alignment: .leading, spacing: 0) {
                    HStack(spacing: 14) {
                        ZStack {
                            Circle()
                                .fill(Color(hex: viewModel.profileAccentColorHex))
                                .frame(width: 40, height: 40)

                            Text(String(viewModel.profileDisplayName.prefix(1)))
                                .font(.system(size: 16, weight: .bold))
                                .foregroundStyle(.white)
                        }

                        Text("設定檔名稱與代表色")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(theme.primaryText)

                        Spacer(minLength: 8)
                    }
                    .padding(.horizontal, 20)
                    .padding(.vertical, 16)

                    BraveNalaRowDivider(theme: theme)

                    HStack(spacing: 10) {
                        BraveNalaTextField(
                            placeholder: "設定檔名稱",
                            text: $draftProfileName,
                            theme: theme
                        )

                        BraveNalaOutlineButton(
                            title: savedProfileNameRecently ? "✓ 已儲存" : "儲存名稱",
                            theme: theme
                        ) {
                            viewModel.setProfileDisplayName(draftProfileName)
                            draftProfileName = viewModel.profileDisplayName
                            triggerBriefFlag { savedProfileNameRecently = $0 }
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.vertical, 14)

                    BraveNalaRowDivider(theme: theme)

                    BraveNalaRow(title: "設定檔代表色", theme: theme) {
                        HStack(spacing: 10) {
                            ForEach(ProfileAccentSwatch.allSwatches) { swatch in
                                let isPicked = viewModel.profileAccentColorHex == swatch.hex
                                Button {
                                    viewModel.setProfileAccentColorHex(swatch.hex)
                                } label: {
                                    ZStack {
                                        Circle()
                                            .fill(Color(hex: swatch.hex))
                                            .frame(width: 24, height: 24)
                                        if isPicked {
                                            Circle()
                                                .stroke(theme.primaryText, lineWidth: 2)
                                                .frame(width: 30, height: 30)
                                        }
                                    }
                                }
                                .buttonStyle(.plain)
                                .help(swatch.name)
                            }
                        }
                    }

                    if let customProfilesView = profilesManagementContent {
                        BraveNalaRowDivider(theme: theme)
                        customProfilesView()
                            .padding(.horizontal, 20)
                            .padding(.vertical, 14)
                    } else if viewModel.onManageProfiles != nil || viewModel.onCreateProfile != nil {
                        BraveNalaRowDivider(theme: theme)
                        BraveNalaRow(title: "管理使用者設定檔", theme: theme) {
                            HStack(spacing: 8) {
                                if viewModel.onCreateProfile != nil {
                                    BraveNalaOutlineButton(title: "新增設定檔", theme: theme) {
                                        viewModel.triggerCreateProfile()
                                    }
                                }
                                if viewModel.onManageProfiles != nil {
                                    BraveNalaOutlineButton(title: "管理設定檔", theme: theme) {
                                        viewModel.openProfilesManagement()
                                    }
                                }
                            }
                        }
                    }
                }
            }

            // Card 2: Startup behavior & specific startup URLs
            BraveNalaCard(theme: theme) {
                VStack(alignment: .leading, spacing: 0) {
                    BraveNalaRow(title: "啟動時", theme: theme) {
                        BraveNalaSelectDropdown(
                            options: StartupPageBehavior.allCases.map {
                                BraveDropdownOption(value: $0, title: $0.displayName)
                            },
                            selection: viewModel.startupBehavior,
                            theme: theme
                        ) { behavior in
                            viewModel.setStartupBehavior(behavior)
                        }
                    }

                    if viewModel.startupBehavior == .specificPages {
                        BraveNalaRowDivider(theme: theme)

                        VStack(alignment: .leading, spacing: 10) {
                            HStack(spacing: 10) {
                                BraveNalaTextField(
                                    placeholder: "輸入網址（例如 https://github.com）",
                                    text: $viewModel.draftStartupURL,
                                    theme: theme
                                )

                                BraveNalaOutlineButton(
                                    title: "新增網頁",
                                    isDisabled: viewModel.draftStartupURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                                    theme: theme
                                ) {
                                    _ = viewModel.addStartupSpecificURL(viewModel.draftStartupURL)
                                }
                            }

                            if viewModel.startupSpecificURLs.isEmpty {
                                Text("尚未新增啟動網頁。")
                                    .font(.system(size: 12))
                                    .foregroundStyle(theme.secondaryText)
                            } else {
                                VStack(spacing: 6) {
                                    ForEach(viewModel.startupSpecificURLs, id: \.self) { url in
                                        HStack(spacing: 8) {
                                            Image(systemName: "globe")
                                                .font(.system(size: 12))
                                                .foregroundStyle(theme.secondaryText)
                                            Text(url)
                                                .font(.system(size: 12.5).monospaced())
                                                .foregroundStyle(theme.primaryText)
                                                .lineLimit(1)
                                                .truncationMode(.middle)
                                            Spacer()
                                            Button("移除", role: .destructive) {
                                                viewModel.removeStartupSpecificURL(url)
                                            }
                                            .buttonStyle(.plain)
                                            .font(.system(size: 12.5, weight: .medium))
                                            .foregroundStyle(.red)
                                        }
                                        .padding(.horizontal, 12)
                                        .padding(.vertical, 8)
                                        .background(theme.dropdownBackground)
                                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                                    }
                                }
                            }
                        }
                        .padding(.horizontal, 20)
                        .padding(.vertical, 14)
                    }
                }
            }

            // Card 3: Default Browser Check
            BraveNalaCard(theme: theme) {
                BraveNalaRow(
                    title: "預設瀏覽器",
                    subtitle: viewModel.isDefaultWebBrowser
                        ? "已是系統預設瀏覽器"
                        : "尚未設為預設瀏覽器",
                    theme: theme
                ) {
                    if viewModel.isDefaultWebBrowser {
                        Text("已設為預設")
                            .font(.system(size: 12, weight: .semibold))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4)
                            .background(Color.green.opacity(0.16))
                            .foregroundStyle(Color(red: 0.30, green: 0.82, blue: 0.48))
                            .clipShape(Capsule())
                    } else {
                        BraveNalaOutlineButton(title: "設為預設", theme: theme) {
                            _ = viewModel.openSystemDefaultBrowserSettings()
                        }
                    }
                }
            }

            // Card 4: Import Bookmarks & Settings
            BraveNalaCard(theme: theme) {
                VStack(alignment: .leading, spacing: 0) {
                    HStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("匯入書籤和設定")
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(theme.primaryText)
                            Text("從其他瀏覽器匯入書籤和設定")
                                .font(.system(size: 12.5))
                                .foregroundStyle(theme.secondaryText)
                        }

                        Spacer(minLength: 8)

                        BraveNalaOutlineButton(
                            title: "重新偵測",
                            isDisabled: viewModel.isMigrating,
                            theme: theme
                        ) {
                            viewModel.refreshDetectedBrowsers()
                        }

                        BraveNalaPrimaryButton(
                            title: viewModel.isMigrating ? "匯入中…" : "全部匯入",
                            isDisabled: viewModel.isMigrating || viewModel.detectedBrowserProfiles.isEmpty,
                            theme: theme
                        ) {
                            Task {
                                await viewModel.migrateAllDetectedProfiles()
                            }
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.vertical, 15)

                    BraveNalaRowDivider(theme: theme)

                    HStack {
                        Text(
                            "書籤：\(viewModel.storedMigrationSnapshot.bookmarks.count) 筆 · 瀏覽紀錄：\(viewModel.storedMigrationSnapshot.history.count) 筆"
                        )
                        .font(.system(size: 12.5))
                        .foregroundStyle(theme.secondaryText)
                        Spacer()
                    }
                    .padding(.horizontal, 20)
                    .padding(.vertical, 11)

                    BraveNalaRowDivider(theme: theme)

                    if viewModel.detectedBrowserProfiles.isEmpty {
                        Text("未偵測到其他瀏覽器設定檔。")
                            .font(.system(size: 12.5))
                            .foregroundStyle(theme.secondaryText)
                            .padding(.horizontal, 20)
                            .padding(.vertical, 16)
                    } else {
                        ForEach(Array(viewModel.detectedBrowserProfiles.enumerated()), id: \.element.id) { index, profile in
                            if index > 0 {
                                BraveNalaRowDivider(theme: theme)
                            }
                            migrationProfileRow(profile)
                        }
                    }
                }
            }
        }
        .onAppear {
            draftProfileName = viewModel.profileDisplayName
            viewModel.refreshDefaultBrowserStatus()
            if viewModel.detectedBrowserProfiles.isEmpty {
                viewModel.refreshDetectedBrowsers()
            }
        }
    }

    private func migrationProfileRow(_ profile: DetectedBrowserProfile) -> some View {
        let justImported = importedProfileIDRecently == profile.id
        return HStack(spacing: 14) {
            Image(systemName: profile.browser.symbolName)
                .font(.system(size: 17))
                .foregroundStyle(theme.accentPeriwinkle)
                .frame(width: 24)

            VStack(alignment: .leading, spacing: 3) {
                Text(profile.displayTitle)
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(theme.primaryText)

                Text(profileSourcesDescription(profile))
                    .font(.system(size: 12.5))
                    .foregroundStyle(theme.secondaryText)
            }

            Spacer(minLength: 10)

            BraveNalaOutlineButton(
                title: justImported ? "✓ 已匯入" : "匯入",
                isDisabled: viewModel.isMigrating,
                theme: theme
            ) {
                Task {
                    if await viewModel.migrateProfile(profile) != nil {
                        importedProfileIDRecently = profile.id
                        try? await Task.sleep(nanoseconds: 1_500_000_000)
                        if importedProfileIDRecently == profile.id {
                            importedProfileIDRecently = nil
                        }
                    }
                }
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 13)
    }

    private func profileSourcesDescription(_ profile: DetectedBrowserProfile) -> String {
        var sources: [String] = []
        if profile.bookmarksPath != nil { sources.append("書籤") }
        if profile.sidebarPath != nil { sources.append("側邊欄") }
        if profile.historyPath != nil { sources.append("瀏覽紀錄") }
        return sources.isEmpty ? "無可用項目" : sources.joined(separator: "、")
    }

    // MARK: - Section 2: 外觀 (.appearance)

    private var appearanceSection: some View {
        VStack(alignment: .leading, spacing: 16) {
            BraveNalaCard(theme: theme) {
                VStack(spacing: 0) {
                    BraveNalaRow(title: "外觀主題", theme: theme) {
                        BraveNalaSelectDropdown(
                            options: BrowserThemeMode.allCases.map {
                                BraveDropdownOption(value: $0, title: $0.displayName)
                            },
                            selection: viewModel.themeMode,
                            theme: theme
                        ) { mode in
                            viewModel.setThemeMode(mode)
                        }
                    }

                    BraveNalaRowDivider(theme: theme)

                    BraveNalaRow(title: "預設網頁縮放", theme: theme) {
                        BraveNalaSelectDropdown(
                            options: BrowserPreferencesStore.supportedZoomPercents.map {
                                BraveDropdownOption(value: $0, title: "\($0)%")
                            },
                            selection: viewModel.defaultPageZoomPercent,
                            theme: theme
                        ) { zoom in
                            viewModel.setDefaultPageZoomPercent(zoom)
                        }
                    }

                    BraveNalaRowDivider(theme: theme)

                    BraveNalaRow(title: "字型大小", theme: theme) {
                        BraveNalaSelectDropdown(
                            options: FontSizePreset.allCases.map {
                                BraveDropdownOption(value: $0, title: $0.displayName)
                            },
                            selection: viewModel.fontSizePreset,
                            theme: theme
                        ) { preset in
                            viewModel.setFontSizePreset(preset)
                        }
                    }

                    BraveNalaRowDivider(theme: theme)

                    BraveNalaRow(title: "書籤列", theme: theme) {
                        BraveNalaSelectDropdown(
                            options: BookmarksBarDisplayMode.allCases.map {
                                BraveDropdownOption(value: $0, title: $0.displayName)
                            },
                            selection: viewModel.bookmarksBarDisplayMode,
                            theme: theme
                        ) { mode in
                            viewModel.setBookmarksBarDisplayMode(mode)
                        }
                    }

                    BraveNalaRowDivider(theme: theme)

                    BraveNalaRow(title: "顯示「分頁搜尋」按鈕", theme: theme) {
                        Toggle(
                            "",
                            isOn: Binding(
                                get: { viewModel.showTabSearchButton },
                                set: { viewModel.setShowTabSearchButton($0) }
                            )
                        )
                        .labelsHidden()
                        .toggleStyle(BraveNalaToggleStyle(theme: theme))
                    }

                    BraveNalaRowDivider(theme: theme)

                    BraveNalaRow(title: "顯示「首頁」按鈕", theme: theme) {
                        Toggle(
                            "",
                            isOn: Binding(
                                get: { viewModel.showHomeButton },
                                set: { viewModel.setShowHomeButton($0) }
                            )
                        )
                        .labelsHidden()
                        .toggleStyle(BraveNalaToggleStyle(theme: theme))
                    }

                    if viewModel.showHomeButton {
                        BraveNalaRowDivider(theme: theme)

                        BraveNalaRow(title: "首頁按鈕目標", theme: theme) {
                            BraveNalaSelectDropdown(
                                options: HomeButtonDestination.allCases.map {
                                    BraveDropdownOption(value: $0, title: $0.displayName)
                                },
                                selection: viewModel.homeButtonDestination,
                                theme: theme
                            ) { destination in
                                viewModel.setHomeButtonDestination(destination)
                            }
                        }

                        if viewModel.homeButtonDestination == .customURL {
                            BraveNalaRowDivider(theme: theme)

                            HStack(spacing: 10) {
                                BraveNalaTextField(
                                    placeholder: "輸入自訂首頁網址（例如 https://example.com）",
                                    text: $draftHomeCustomURL,
                                    theme: theme
                                )

                                BraveNalaOutlineButton(
                                    title: savedHomeURLRecently ? "✓ 已儲存" : "儲存",
                                    theme: theme
                                ) {
                                    if viewModel.setHomeButtonCustomURL(draftHomeCustomURL) {
                                        draftHomeCustomURL = viewModel.homeButtonCustomURL
                                        triggerBriefFlag { savedHomeURLRecently = $0 }
                                    }
                                }
                            }
                            .padding(.horizontal, 20)
                            .padding(.vertical, 12)
                        }
                    }

                    BraveNalaRowDivider(theme: theme)

                    BraveNalaRow(title: "顯示 AI 智慧工具箱按鈕", theme: theme) {
                        Toggle(
                            "",
                            isOn: Binding(
                                get: { viewModel.showAiToolboxButton },
                                set: { viewModel.setShowAiToolboxButton($0) }
                            )
                        )
                        .labelsHidden()
                        .toggleStyle(BraveNalaToggleStyle(theme: theme))
                    }

                    BraveNalaRowDivider(theme: theme)

                    BraveNalaRow(title: "顯示操作錄製按鈕", theme: theme) {
                        Toggle(
                            "",
                            isOn: Binding(
                                get: { viewModel.showWorkflowRecorderButton },
                                set: { viewModel.setShowWorkflowRecorderButton($0) }
                            )
                        )
                        .labelsHidden()
                        .toggleStyle(BraveNalaToggleStyle(theme: theme))
                    }

                    BraveNalaRowDivider(theme: theme)

                    BraveNalaRow(title: "在網址列顯示自動完成建議", theme: theme) {
                        Toggle(
                            "",
                            isOn: Binding(
                                get: { viewModel.showOmniboxSuggestions },
                                set: { viewModel.setShowOmniboxSuggestions($0) }
                            )
                        )
                        .labelsHidden()
                        .toggleStyle(BraveNalaToggleStyle(theme: theme))
                    }
                }
            }

            BraveNalaCard(theme: theme) {
                VStack(alignment: .leading, spacing: 0) {
                    Text("側邊欄")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(theme.primaryText)
                        .padding(.horizontal, 20)
                        .padding(.vertical, 14)

                    BraveNalaRowDivider(theme: theme)

                    BraveNalaRow(title: "顯示側邊欄", theme: theme) {
                        BraveNalaSelectDropdown(
                            options: SidePanelDisplayBehavior.allCases.map {
                                BraveDropdownOption(value: $0, title: $0.displayName)
                            },
                            selection: viewModel.sidePanelDisplayBehavior,
                            theme: theme
                        ) { behavior in
                            viewModel.setSidePanelDisplayBehavior(behavior)
                        }
                    }

                    BraveNalaRowDivider(theme: theme)

                    BraveNalaRow(title: "側邊欄位置", theme: theme) {
                        BraveNalaSelectDropdown(
                            options: SidePanelPosition.allCases.map {
                                BraveDropdownOption(value: $0, title: $0.displayName)
                            },
                            selection: viewModel.sidePanelPosition,
                            theme: theme
                        ) { position in
                            viewModel.setSidePanelPosition(position)
                        }
                    }

                    BraveNalaRowDivider(theme: theme)

                    BraveNalaRow(title: "允許 AI 讀取側邊欄內容", theme: theme) {
                        Toggle(
                            "",
                            isOn: Binding(
                                get: { viewModel.defaultSidePanelAiReadEnabled },
                                set: { viewModel.setDefaultSidePanelAiReadEnabled($0) }
                            )
                        )
                        .labelsHidden()
                        .toggleStyle(BraveNalaToggleStyle(theme: theme))
                        .disabled(!viewModel.isSidePanelEnabled)
                    }
                }
            }
        }
        .onAppear {
            draftHomeCustomURL = viewModel.homeButtonCustomURL
        }
    }

    // MARK: - Section 3: 內容 (.content)

    private var contentSection: some View {
        VStack(alignment: .leading, spacing: 16) {
            // Card 1: New Tab Page
            BraveNalaCard(theme: theme) {
                VStack(alignment: .leading, spacing: 0) {
                    Text("新分頁")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(theme.primaryText)
                        .padding(.horizontal, 20)
                        .padding(.vertical, 14)

                    BraveNalaRowDivider(theme: theme)

                    BraveNalaRow(title: "顯示背景", theme: theme) {
                        Toggle(
                            "",
                            isOn: Binding(
                                get: { viewModel.newTabUseAuroraBackground },
                                set: { viewModel.setNewTabUseAuroraBackground($0) }
                            )
                        )
                        .labelsHidden()
                        .toggleStyle(BraveNalaToggleStyle(theme: theme))
                    }

                    BraveNalaRowDivider(theme: theme)

                    BraveNalaRow(title: "顯示統計資訊卡片", theme: theme) {
                        Toggle(
                            "",
                            isOn: Binding(
                                get: { viewModel.newTabShowStatsCard },
                                set: { viewModel.setNewTabShowStatsCard($0) }
                            )
                        )
                        .labelsHidden()
                        .toggleStyle(BraveNalaToggleStyle(theme: theme))
                    }

                    BraveNalaRowDivider(theme: theme)

                    BraveNalaRow(title: "顯示快速存取", theme: theme) {
                        Toggle(
                            "",
                            isOn: Binding(
                                get: { viewModel.newTabShowQuickAccessCard },
                                set: { viewModel.setNewTabShowQuickAccessCard($0) }
                            )
                        )
                        .labelsHidden()
                        .toggleStyle(BraveNalaToggleStyle(theme: theme))
                    }
                }
            }

            // Card 2: Fonts, Autoplay & PDF
            BraveNalaCard(theme: theme) {
                VStack(alignment: .leading, spacing: 0) {
                    Text("字型、媒體與文件")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(theme.primaryText)
                        .padding(.horizontal, 20)
                        .padding(.vertical, 14)

                    BraveNalaRowDivider(theme: theme)

                    BraveNalaRow(title: "預設字型", theme: theme) {
                        BraveNalaSelectDropdown(
                            options: DefaultFontFamily.allCases.map {
                                BraveDropdownOption(value: $0, title: $0.displayName)
                            },
                            selection: viewModel.defaultFontFamily,
                            theme: theme
                        ) { family in
                            viewModel.setDefaultFontFamily(family)
                        }
                    }

                    BraveNalaRowDivider(theme: theme)

                    BraveNalaRow(title: "網頁自動播放", theme: theme) {
                        BraveNalaSelectDropdown(
                            options: MediaAutoplayPolicy.allCases.map {
                                BraveDropdownOption(value: $0, title: $0.displayName)
                            },
                            selection: viewModel.mediaAutoplayPolicy,
                            theme: theme
                        ) { policy in
                            viewModel.setMediaAutoplayPolicy(policy)
                        }
                    }

                    BraveNalaRowDivider(theme: theme)

                    BraveNalaRow(title: "PDF 檢視方式", theme: theme) {
                        BraveNalaSelectDropdown(
                            options: PdfViewingMode.allCases.map {
                                BraveDropdownOption(value: $0, title: $0.displayName)
                            },
                            selection: viewModel.pdfViewingMode,
                            theme: theme
                        ) { mode in
                            viewModel.setPdfViewingMode(mode)
                        }
                    }

                    BraveNalaRowDivider(theme: theme)

                    BraveNalaRow(
                        title: "YouTube 直播倍速保護",
                        subtitle: "避免直播串流因倍速播放異常中斷",
                        theme: theme
                    ) {
                        Toggle(
                            "",
                            isOn: Binding(
                                get: { viewModel.youtubeLive4xGuardEnabled },
                                set: { viewModel.setYoutubeLive4xGuardEnabled($0) }
                            )
                        )
                        .labelsHidden()
                        .toggleStyle(BraveNalaToggleStyle(theme: theme))
                    }

                    BraveNalaRowDivider(theme: theme)

                    BraveNalaRow(title: "文章頁自動進入閱讀模式", theme: theme) {
                        Toggle(
                            "",
                            isOn: Binding(
                                get: { viewModel.autoReaderModeEnabled },
                                set: { viewModel.setAutoReaderModeEnabled($0) }
                            )
                        )
                        .labelsHidden()
                        .toggleStyle(BraveNalaToggleStyle(theme: theme))
                    }
                }
            }

            // Card 3: Default Site Permissions
            BraveNalaCard(theme: theme) {
                let permissionOptions = SitePermissionPolicy.allCases.map {
                    BraveDropdownOption(value: $0, title: $0.displayName)
                }

                VStack(alignment: .leading, spacing: 0) {
                    Text("網站權限預設行為")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(theme.primaryText)
                        .padding(.horizontal, 20)
                        .padding(.vertical, 14)

                    BraveNalaRowDivider(theme: theme)

                    BraveNalaRow(title: "定位", theme: theme) {
                        BraveNalaSelectDropdown(
                            options: permissionOptions,
                            selection: viewModel.locationPermission,
                            theme: theme
                        ) { policy in
                            viewModel.setLocationPermission(policy)
                        }
                    }

                    BraveNalaRowDivider(theme: theme)

                    BraveNalaRow(title: "相機", theme: theme) {
                        BraveNalaSelectDropdown(
                            options: permissionOptions,
                            selection: viewModel.cameraPermission,
                            theme: theme
                        ) { policy in
                            viewModel.setCameraPermission(policy)
                        }
                    }

                    BraveNalaRowDivider(theme: theme)

                    BraveNalaRow(title: "麥克風", theme: theme) {
                        BraveNalaSelectDropdown(
                            options: permissionOptions,
                            selection: viewModel.microphonePermission,
                            theme: theme
                        ) { policy in
                            viewModel.setMicrophonePermission(policy)
                        }
                    }

                    BraveNalaRowDivider(theme: theme)

                    BraveNalaRow(title: "通知", theme: theme) {
                        BraveNalaSelectDropdown(
                            options: permissionOptions,
                            selection: viewModel.notificationsPermission,
                            theme: theme
                        ) { policy in
                            viewModel.setNotificationsPermission(policy)
                        }
                    }

                    BraveNalaRowDivider(theme: theme)

                    BraveNalaRow(title: "剪貼簿", theme: theme) {
                        BraveNalaSelectDropdown(
                            options: permissionOptions,
                            selection: viewModel.clipboardPermission,
                            theme: theme
                        ) { policy in
                            viewModel.setClipboardPermission(policy)
                        }
                    }
                }
            }
        }
    }

    // MARK: - Section 4: 防護 (.shields)

    private var shieldsSection: some View {
        VStack(alignment: .leading, spacing: 16) {
            BraveNalaCard(theme: theme) {
                VStack(alignment: .leading, spacing: 0) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("預設防護設定")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(theme.primaryText)

                        Text("以下設定套用於所有網站，個別網站的防護調整不會被覆蓋。")
                            .font(.system(size: 12.5))
                            .foregroundStyle(theme.secondaryText)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.horizontal, 20)
                    .padding(.vertical, 16)

                    BraveNalaRowDivider(theme: theme)

                    BraveNalaRow(title: "在 Shields 圖示上顯示封鎖項目數量", theme: theme) {
                        Toggle(
                            "",
                            isOn: Binding(
                                get: { viewModel.showShieldsBlockedCount },
                                set: { viewModel.setShowShieldsBlockedCount($0) }
                            )
                        )
                        .labelsHidden()
                        .toggleStyle(BraveNalaToggleStyle(theme: theme))
                    }

                    BraveNalaRowDivider(theme: theme)

                    BraveNalaRow(title: "追蹤器與廣告封鎖", theme: theme) {
                        BraveNalaSelectDropdown(
                            options: SettingsViewModel.shieldLevelOptions.map {
                                BraveDropdownOption(value: $0, title: SettingsViewModel.displayName(for: $0))
                            },
                            selection: viewModel.defaultShieldLevel,
                            theme: theme
                        ) { level in
                            viewModel.setDefaultShieldLevel(level)
                        }
                    }

                    BraveNalaRowDivider(theme: theme)

                    BraveNalaRow(title: "升級連線為 HTTPS", theme: theme) {
                        BraveNalaSelectDropdown(
                            options: HttpsUpgradeLevel.allCases.map {
                                BraveDropdownOption(value: $0, title: $0.displayName)
                            },
                            selection: viewModel.httpsUpgradeLevel,
                            theme: theme
                        ) { level in
                            viewModel.setHttpsUpgradeLevel(level)
                        }
                    }

                    BraveNalaRowDivider(theme: theme)

                    BraveNalaRow(title: "封鎖 Cookie", theme: theme) {
                        BraveNalaSelectDropdown(
                            options: SettingsViewModel.cookieBlockingOptions.map {
                                BraveDropdownOption(value: $0, title: $0)
                            },
                            selection: viewModel.cookieBlockingLevel,
                            theme: theme
                        ) { option in
                            viewModel.setCookieBlockingLevel(option)
                        }
                    }

                    BraveNalaRowDivider(theme: theme)

                    BraveNalaRow(title: "封鎖指紋追蹤", theme: theme) {
                        BraveNalaSelectDropdown(
                            options: FingerprintingBlockingLevel.allCases.map {
                                BraveDropdownOption(value: $0, title: $0.displayName)
                            },
                            selection: viewModel.fingerprintingBlockingLevel,
                            theme: theme
                        ) { level in
                            viewModel.setFingerprintingBlockingLevel(level)
                        }
                    }

                    BraveNalaRowDivider(theme: theme)

                    BraveNalaRow(
                        title: "封鎖指令碼",
                        subtitle: "封鎖網頁 JavaScript（可能影響部分網站運作）",
                        theme: theme
                    ) {
                        Toggle(
                            "",
                            isOn: Binding(
                                get: { viewModel.blockScriptsByDefault },
                                set: { viewModel.setBlockScriptsByDefault($0) }
                            )
                        )
                        .labelsHidden()
                        .toggleStyle(BraveNalaToggleStyle(theme: theme))
                    }

                    BraveNalaRowDivider(theme: theme)

                    BraveNalaRow(title: "封鎖社群媒體嵌入元件", theme: theme) {
                        Toggle(
                            "",
                            isOn: Binding(
                                get: { viewModel.blockSocialEmbeds },
                                set: { viewModel.setBlockSocialEmbeds($0) }
                            )
                        )
                        .labelsHidden()
                        .toggleStyle(BraveNalaToggleStyle(theme: theme))
                    }
                }
            }
        }
    }

    // MARK: - Section 5: 隱私權和安全性 (.security)

    private var securitySection: some View {
        VStack(alignment: .leading, spacing: 16) {
            if viewModel.isGuardRelaxed {
                HStack(alignment: .center, spacing: 12) {
                    Image(systemName: "exclamationmark.shield.fill")
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(.orange)

                    VStack(alignment: .leading, spacing: 3) {
                        Text(
                            viewModel.isDualZeroAiSecurityTestBypassActive
                                ? "GUARD RELAXED — 安全測試模式生效中（雙 Zero-AI 已關閉）"
                                : "GUARD RELAXED — 專家模式生效中"
                        )
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(theme.primaryText)
                        Text(
                            viewModel.isDualZeroAiSecurityTestBypassActive
                                ? "已暫時解除高風險確認、跨源污點與遠端 MCP 攔截以利安全測試（保留 Esc 急停與本機稽核日誌）；重新開啟任一 Zero-AI 開關或 30 分鐘／關窗後將自動加回全部防線。"
                                : "目前部分安全限制已放寬，預設於 30 分鐘後或關閉視窗時自動復原。"
                        )
                            .font(.system(size: 12.5))
                            .foregroundStyle(theme.secondaryText)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    Spacer(minLength: 8)

                    BraveNalaOutlineButton(
                        title: "還原預設",
                        tint: .orange,
                        theme: theme
                    ) {
                        viewModel.restoreSafeDefaults()
                    }
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 14)
                .background(Color.orange.opacity(0.11))
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .stroke(Color.orange.opacity(0.32), lineWidth: 1)
                )
            }

            if let error = viewModel.securityErrorMessage {
                BraveNalaDismissibleAlertBanner(
                    kind: .error,
                    message: error,
                    theme: theme
                ) {
                    viewModel.dismissSecurityError()
                }
            }

            // Card 1: Clear Browsing Data
            BraveNalaCard(theme: theme) {
                VStack(alignment: .leading, spacing: 0) {
                    Text("清除瀏覽資料")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(theme.primaryText)
                        .padding(.horizontal, 20)
                        .padding(.vertical, 14)

                    BraveNalaRowDivider(theme: theme)

                    BraveNalaRow(title: "時間範圍", theme: theme) {
                        BraveNalaSelectDropdown(
                            options: ClearBrowsingDataOptions.timeRangePresets.map { preset in
                                BraveDropdownOption(value: preset.hours ?? -1, title: preset.title)
                            },
                            selection: viewModel.clearBrowsingDataOptions.timeRangeHours ?? -1,
                            theme: theme
                        ) { selected in
                            viewModel.clearBrowsingDataOptions.timeRangeHours = (selected == -1) ? nil : selected
                        }
                    }

                    BraveNalaRowDivider(theme: theme)

                    BraveNalaRow(
                        title: "瀏覽紀錄",
                        subtitle: "共 \(viewModel.storedMigrationSnapshot.history.count) 筆",
                        theme: theme
                    ) {
                        Toggle("", isOn: $viewModel.clearBrowsingDataOptions.clearHistory)
                            .labelsHidden()
                            .toggleStyle(BraveNalaToggleStyle(theme: theme))
                    }

                    BraveNalaRowDivider(theme: theme)

                    BraveNalaRow(title: "Cookie 與網站資料", theme: theme) {
                        Toggle("", isOn: $viewModel.clearBrowsingDataOptions.clearCookies)
                            .labelsHidden()
                            .toggleStyle(BraveNalaToggleStyle(theme: theme))
                    }

                    BraveNalaRowDivider(theme: theme)

                    BraveNalaRow(title: "快取圖片與檔案", theme: theme) {
                        Toggle("", isOn: $viewModel.clearBrowsingDataOptions.clearCache)
                            .labelsHidden()
                            .toggleStyle(BraveNalaToggleStyle(theme: theme))
                    }

                    BraveNalaRowDivider(theme: theme)

                    BraveNalaRow(title: "下載紀錄", theme: theme) {
                        Toggle("", isOn: $viewModel.clearBrowsingDataOptions.clearDownloadHistory)
                            .labelsHidden()
                            .toggleStyle(BraveNalaToggleStyle(theme: theme))
                    }

                    BraveNalaRowDivider(theme: theme)

                    HStack {
                        Spacer()
                        BraveNalaPrimaryButton(
                            title: clearedBrowsingDataRecently ? "✓ 已清除" : "清除資料",
                            isDisabled: !viewModel.clearBrowsingDataOptions.clearHistory
                                && !viewModel.clearBrowsingDataOptions.clearCookies
                                && !viewModel.clearBrowsingDataOptions.clearCache
                                && !viewModel.clearBrowsingDataOptions.clearDownloadHistory,
                            theme: theme
                        ) {
                            _ = viewModel.performClearBrowsingData()
                            triggerBriefFlag { clearedBrowsingDataRecently = $0 }
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.vertical, 13)
                }
            }

            // Card 2: Safe Browsing, DNS over HTTPS & Do Not Track
            BraveNalaCard(theme: theme) {
                VStack(alignment: .leading, spacing: 0) {
                    Text("安全性")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(theme.primaryText)
                        .padding(.horizontal, 20)
                        .padding(.vertical, 14)

                    BraveNalaRowDivider(theme: theme)

                    BraveNalaRow(title: "安全瀏覽保護層級", theme: theme) {
                        BraveNalaSelectDropdown(
                            options: SafeBrowsingLevel.allCases.map {
                                BraveDropdownOption(value: $0, title: $0.displayName)
                            },
                            selection: viewModel.safeBrowsingLevel,
                            theme: theme
                        ) { level in
                            viewModel.setSafeBrowsingLevel(level)
                        }
                    }

                    BraveNalaRowDivider(theme: theme)

                    BraveNalaRow(title: "DNS over HTTPS 供應商", theme: theme) {
                        BraveNalaSelectDropdown(
                            options: DnsOverHttpsProvider.allCases.map {
                                BraveDropdownOption(value: $0, title: $0.displayName)
                            },
                            selection: viewModel.dnsOverHttpsProvider,
                            theme: theme
                        ) { provider in
                            viewModel.setDnsOverHttpsProvider(provider)
                        }
                    }

                    BraveNalaRowDivider(theme: theme)

                    BraveNalaRow(title: "隨瀏覽流量傳送「請勿追蹤 (Do Not Track)」要求", theme: theme) {
                        Toggle(
                            "",
                            isOn: Binding(
                                get: { viewModel.sendDoNotTrackHeader },
                                set: { viewModel.setSendDoNotTrackHeader($0) }
                            )
                        )
                        .labelsHidden()
                        .toggleStyle(BraveNalaToggleStyle(theme: theme))
                    }

                    BraveNalaRowDivider(theme: theme)

                    BraveNalaRow(title: "傳送全域隱私控制 (GPC) 訊號", theme: theme) {
                        Toggle(
                            "",
                            isOn: Binding(
                                get: { viewModel.globalPrivacyControlEnabled },
                                set: { viewModel.setGlobalPrivacyControlEnabled($0) }
                            )
                        )
                        .labelsHidden()
                        .toggleStyle(BraveNalaToggleStyle(theme: theme))
                    }

                    BraveNalaRowDivider(theme: theme)

                    BraveNalaRow(title: "封鎖第三方 Cookie", theme: theme) {
                        Toggle(
                            "",
                            isOn: Binding(
                                get: { viewModel.blockThirdPartyCookies },
                                set: { viewModel.setBlockThirdPartyCookies($0) }
                            )
                        )
                        .labelsHidden()
                        .toggleStyle(BraveNalaToggleStyle(theme: theme))
                    }

                    BraveNalaRowDivider(theme: theme)

                    BraveNalaRow(title: "關閉瀏覽器時自動清除瀏覽資料", theme: theme) {
                        Toggle(
                            "",
                            isOn: Binding(
                                get: { viewModel.clearBrowsingDataOnExit },
                                set: { viewModel.setClearBrowsingDataOnExit($0) }
                            )
                        )
                        .labelsHidden()
                        .toggleStyle(BraveNalaToggleStyle(theme: theme))
                    }
                }
            }

            // Card 3: Zero-AI, Red-Tier & Expert Mode Security Policy (Touch ID gated)
            BraveNalaCard(theme: theme) {
                VStack(spacing: 0) {
                    BraveNalaRow(
                        title: "Zero-AI 敏感網域防護",
                        subtitle: "阻止 AI 讀取金融、密碼管理、醫療與政府網站；若與 Ora AI 側邊欄 Zero-AI 同時關閉，將解除所有可放寬安全防線供安全測試，重新開啟任一開關即自動加回全部防線",
                        theme: theme
                    ) {
                        Toggle("", isOn: $viewModel.draftPolicy.zeroAiDomainsEnabled)
                            .labelsHidden()
                            .toggleStyle(BraveNalaToggleStyle(theme: theme))
                    }

                    BraveNalaRowDivider(theme: theme)

                    VStack(alignment: .leading, spacing: 10) {
                        Text("例外白名單")
                            .font(.system(size: 14, weight: .medium))
                            .foregroundStyle(theme.primaryText)

                        HStack(spacing: 10) {
                            BraveNalaTextField(
                                placeholder: "輸入網域（例如 staging.example.com）",
                                text: $viewModel.newAllowlistDomain,
                                theme: theme
                            )

                            BraveNalaOutlineButton(
                                title: "新增",
                                isDisabled: viewModel.newAllowlistDomain.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                                theme: theme
                            ) {
                                viewModel.addDraftAllowlistDomain()
                            }
                        }

                        if !viewModel.draftPolicy.userAllowlistDomains.isEmpty {
                            VStack(spacing: 6) {
                                ForEach(viewModel.draftPolicy.userAllowlistDomains, id: \.self) { domain in
                                    HStack {
                                        Image(systemName: "globe")
                                            .font(.system(size: 12))
                                            .foregroundStyle(theme.secondaryText)
                                        Text(domain)
                                            .font(.system(size: 12.5).monospaced())
                                            .foregroundStyle(theme.primaryText)
                                        Spacer()
                                        Button("移除", role: .destructive) {
                                            viewModel.removeDraftAllowlistDomain(domain)
                                        }
                                        .buttonStyle(.plain)
                                        .font(.system(size: 12.5, weight: .medium))
                                        .foregroundStyle(.red)
                                    }
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 8)
                                    .background(theme.dropdownBackground)
                                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                                }
                            }
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.vertical, 14)

                    BraveNalaRowDivider(theme: theme)

                    BraveNalaRow(title: "高風險操作確認策略", theme: theme) {
                        BraveNalaSelectDropdown(
                            options: [
                                BraveDropdownOption(value: RedActionPolicy.strict, title: "嚴格確認（預設）"),
                                BraveDropdownOption(value: RedActionPolicy.criticalOnly, title: "僅關鍵操作"),
                                BraveDropdownOption(value: RedActionPolicy.expertAutoApprove, title: "專家自動核准"),
                            ],
                            selection: viewModel.draftPolicy.redActionPolicy,
                            theme: theme
                        ) { policy in
                            viewModel.draftPolicy.redActionPolicy = policy
                        }
                    }

                    BraveNalaRowDivider(theme: theme)

                    BraveNalaRow(title: "跨來源汙點追蹤", theme: theme) {
                        Toggle("", isOn: $viewModel.draftPolicy.crossPaneTaintTrackingEnabled)
                            .labelsHidden()
                            .toggleStyle(BraveNalaToggleStyle(theme: theme))
                    }

                    BraveNalaRowDivider(theme: theme)

                    BraveNalaRow(title: "單次 Agent 步數上限", theme: theme) {
                        HStack(spacing: 10) {
                            Text("\(viewModel.draftPolicy.maxAgentSteps) 步")
                                .font(.system(size: 13.5, weight: .medium).monospacedDigit())
                                .foregroundStyle(theme.primaryText)
                                .frame(minWidth: 48, alignment: .trailing)

                            Stepper(
                                "",
                                value: $viewModel.draftPolicy.maxAgentSteps,
                                in: SecurityPolicyConfig.minAgentSteps...SecurityPolicyConfig.maxExpertAgentSteps
                            )
                            .labelsHidden()
                        }
                    }

                    BraveNalaRowDivider(theme: theme)

                    BraveNalaRow(title: "30 分鐘後自動復原預設安全值", theme: theme) {
                        Toggle(
                            "",
                            isOn: Binding(
                                get: { viewModel.draftPolicy.autoRevertMinutes != nil },
                                set: { enabled in
                                    viewModel.draftPolicy.autoRevertMinutes = enabled
                                        ? SecurityPolicyConfig.defaultAutoRevertMinutes
                                        : nil
                                }
                            )
                        )
                        .labelsHidden()
                        .toggleStyle(BraveNalaToggleStyle(theme: theme))
                    }

                    BraveNalaRowDivider(theme: theme)

                    BraveNalaRow(title: "關閉視窗時自動復原", theme: theme) {
                        Toggle("", isOn: $viewModel.draftPolicy.autoRevertOnWindowClose)
                            .labelsHidden()
                            .toggleStyle(BraveNalaToggleStyle(theme: theme))
                    }

                    BraveNalaRowDivider(theme: theme)

                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: "lock.fill")
                            .font(.system(size: 12))
                            .foregroundStyle(theme.secondaryText)
                            .padding(.top, 2)
                        Text("按 Esc 隨時可中斷進行中的自動化操作；所有放寬設定均需透過 Touch ID 或系統密碼驗證並記錄於稽核日誌。")
                            .font(.system(size: 12.5))
                            .foregroundStyle(theme.secondaryText)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.horizontal, 20)
                    .padding(.vertical, 14)
                }
            }

            HStack(spacing: 10) {
                Spacer()
                BraveNalaOutlineButton(title: "捨棄變更", theme: theme) {
                    viewModel.refreshSecurityPolicy()
                }

                BraveNalaPrimaryButton(
                    title: viewModel.isAuthenticating ? "驗證中…" : "透過 Touch ID 套用",
                    isDisabled: viewModel.isAuthenticating,
                    theme: theme
                ) {
                    Task {
                        await viewModel.applySecurityPolicy()
                    }
                }
            }
        }
    }

    // MARK: - Section 6: 搜尋引擎 (.searchEngine)

    private var searchEngineSection: some View {
        let engineOptions = ExtendedSearchEngine.allCases.map {
            BraveDropdownOption(value: $0, title: $0.displayName)
        }

        return VStack(alignment: .leading, spacing: 16) {
            BraveNalaCard(theme: theme) {
                VStack(alignment: .leading, spacing: 0) {
                    // Row 1: Normal Window Search Engine
                    BraveNalaRow(
                        title: "一般視窗",
                        subtitle: "網址列中使用的預設搜尋引擎",
                        theme: theme
                    ) {
                        HStack(spacing: 10) {
                            ExtendedSearchEngineBadge(engine: viewModel.selectedSearchEngine)
                            BraveNalaSelectDropdown(
                                options: engineOptions,
                                selection: viewModel.selectedSearchEngine,
                                theme: theme
                            ) { engine in
                                viewModel.setSelectedSearchEngine(engine)
                            }
                        }
                    }

                    BraveNalaRowDivider(theme: theme)

                    // Row 2: Private Window Independent Search Engine
                    BraveNalaRow(
                        title: "無痕視窗",
                        subtitle: "無痕視窗網址列使用的搜尋引擎",
                        theme: theme
                    ) {
                        HStack(spacing: 10) {
                            ExtendedSearchEngineBadge(engine: viewModel.selectedPrivateSearchEngine)
                            BraveNalaSelectDropdown(
                                options: engineOptions,
                                selection: viewModel.selectedPrivateSearchEngine,
                                theme: theme
                            ) { engine in
                                viewModel.setSelectedPrivateSearchEngine(engine)
                            }
                        }
                    }

                    BraveNalaRowDivider(theme: theme)

                    // Row 3: Expandable Search Engine Manager
                    Button {
                        withAnimation(.easeInOut(duration: 0.16)) {
                            isManageSearchEnginesExpanded.toggle()
                        }
                    } label: {
                        HStack {
                            Text("管理搜尋引擎")
                                .font(.system(size: 14, weight: .medium))
                                .foregroundStyle(theme.primaryText)
                            Spacer()
                            Image(systemName: isManageSearchEnginesExpanded ? "chevron.down" : "chevron.right")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(theme.secondaryText)
                        }
                        .padding(.horizontal, 20)
                        .padding(.vertical, 16)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    if isManageSearchEnginesExpanded {
                        ForEach(ExtendedSearchEngine.allCases) { engine in
                            BraveNalaRowDivider(theme: theme)
                            let isCurrent = viewModel.selectedSearchEngine == engine
                            HStack(spacing: 12) {
                                ExtendedSearchEngineBadge(engine: engine)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(engine.displayName)
                                        .font(.system(size: 13.5, weight: .medium))
                                        .foregroundStyle(theme.primaryText)
                                    Text(engine.urlTemplate)
                                        .font(.system(size: 12).monospaced())
                                        .foregroundStyle(theme.secondaryText)
                                        .lineLimit(1)
                                }
                                Spacer(minLength: 8)
                                if isCurrent {
                                    Text("預設")
                                        .font(.system(size: 11.5, weight: .semibold))
                                        .padding(.horizontal, 9)
                                        .padding(.vertical, 4)
                                        .background(theme.accentPeriwinkle.opacity(0.16))
                                        .foregroundStyle(theme.accentPeriwinkle)
                                        .clipShape(Capsule())
                                } else {
                                    BraveNalaOutlineButton(title: "設為預設", theme: theme) {
                                        viewModel.setSelectedSearchEngine(engine)
                                    }
                                }
                            }
                            .padding(.horizontal, 20)
                            .padding(.vertical, 12)
                        }
                    }
                }
            }
        }
    }

    // MARK: - Section 7: 擴充功能 (.extensions)

    private var extensionsSection: some View {
        let installedPaths = Set(viewModel.installedChromeExtensions.map(\.installPath))
        let legacyOnlyExtensions = viewModel.loadedExtensions.filter { !installedPaths.contains($0.directoryPath) }

        return VStack(alignment: .leading, spacing: 16) {
            if let error = viewModel.extensionsErrorMessage {
                BraveNalaDismissibleAlertBanner(
                    kind: .error,
                    message: error,
                    theme: theme
                ) {
                    viewModel.dismissExtensionsError()
                }
            }

            // Card 1: Top Developer Mode Bar + Chrome Web Store Entry (Brave-aligned)
            BraveNalaCard(theme: theme) {
                VStack(alignment: .leading, spacing: 0) {
                    BraveNalaRow(title: "開發人員模式", theme: theme) {
                        Toggle(
                            "",
                            isOn: Binding(
                                get: { viewModel.developerModeEnabled },
                                set: { viewModel.setDeveloperModeEnabled($0) }
                            )
                        )
                        .labelsHidden()
                        .toggleStyle(BraveNalaToggleStyle(theme: theme))
                    }

                    if viewModel.developerModeEnabled {
                        BraveNalaRowDivider(theme: theme)

                        VStack(alignment: .leading, spacing: 12) {
                            HStack(spacing: 10) {
                                BraveNalaOutlineButton(title: "載入未封裝項目…", theme: theme) {
                                    chooseUnpackedChromeExtensionFolder()
                                }

                                Spacer(minLength: 8)
                            }

                            HStack(spacing: 10) {
                                BraveNalaIMETextField(
                                    placeholder: "從 Chrome 線上應用程式商店網址或 32 碼 ID 安裝",
                                    text: $viewModel.chromeExtensionInstallInput,
                                    theme: theme,
                                    onSubmit: {
                                        Task {
                                            _ = await viewModel.installChromeExtensionFromInput()
                                        }
                                    }
                                )

                                BraveNalaPrimaryButton(
                                    title: viewModel.isInstallingChromeExtension ? "安裝中…" : "安裝",
                                    isDisabled: viewModel.isInstallingChromeExtension
                                        || viewModel.chromeExtensionInstallInput
                                            .trimmingCharacters(in: .whitespacesAndNewlines)
                                            .isEmpty,
                                    theme: theme
                                ) {
                                    Task {
                                        _ = await viewModel.installChromeExtensionFromInput()
                                    }
                                }
                            }

                            ChromeExtensionInstallProgressView(
                                manager: viewModel.chromeExtensionManager,
                                theme: theme
                            )
                        }
                        .padding(.horizontal, 20)
                        .padding(.vertical, 14)
                    }

                    BraveNalaRowDivider(theme: theme)

                    BraveNalaRow(
                        title: "Chrome 線上應用程式商店",
                        subtitle: "瀏覽並安裝瀏覽器擴充功能",
                        theme: theme
                    ) {
                        BraveNalaPrimaryButton(title: "前往 Chrome 線上應用程式商店", theme: theme) {
                            viewModel.openChromeWebStore()
                        }
                    }
                }
            }

            // Subtle, non-intrusive relaunch strip shown only when newly installed extensions need CEF restart
            if viewModel.hasExtensionsPendingRestart {
                HStack(spacing: 12) {
                    Image(systemName: "arrow.clockwise.circle")
                        .font(.system(size: 16, weight: .medium))
                        .foregroundStyle(theme.accentPeriwinkle)

                    Text("新安裝的擴充功能需重新啟動 Prism 以啟用完整背景服務")
                        .font(.system(size: 13))
                        .foregroundStyle(theme.primaryText)
                        .fixedSize(horizontal: false, vertical: true)

                    Spacer(minLength: 8)

                    BraveNalaPrimaryButton(title: "立即重新啟動", theme: theme) {
                        viewModel.requestAppRelaunchForExtensions()
                    }
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 12)
                .background(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(theme.accentPeriwinkle.opacity(0.10))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .stroke(theme.accentPeriwinkle.opacity(0.28), lineWidth: 1)
                )
            }

            // Card 2: Installed Extensions List (Live two-way sync with ChromeExtensionManager.shared)
            BraveNalaCard(theme: theme) {
                VStack(alignment: .leading, spacing: 0) {
                    HStack(spacing: 10) {
                        Text("已安裝的擴充功能（\(viewModel.installedChromeExtensions.count)）")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(theme.primaryText)
                        Spacer(minLength: 8)
                    }
                    .padding(.horizontal, 20)
                    .padding(.vertical, 14)

                    if viewModel.installedChromeExtensions.isEmpty && legacyOnlyExtensions.isEmpty {
                        BraveNalaRowDivider(theme: theme)
                        Text("尚未安裝擴充功能。可前往 Chrome 線上應用程式商店安裝，或開啟開發人員模式載入本機項目。")
                            .font(.system(size: 12.5))
                            .foregroundStyle(theme.secondaryText)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.horizontal, 20)
                            .padding(.vertical, 16)
                    } else {
                        ForEach(viewModel.installedChromeExtensions) { record in
                            BraveNalaRowDivider(theme: theme)
                            chromeExtensionCardRow(record)
                        }
                        ForEach(legacyOnlyExtensions) { ext in
                            BraveNalaRowDivider(theme: theme)
                            extensionRecordRow(ext)
                        }
                    }
                }
            }

            // Card 3: Built-in Modules
            BraveNalaCard(theme: theme) {
                VStack(spacing: 0) {
                    BraveNalaRow(title: "內建 PDF 檢視器", theme: theme) {
                        Toggle(
                            "",
                            isOn: Binding(
                                get: { viewModel.builtInPdfViewerEnabled },
                                set: { viewModel.setBuiltInPdfViewerEnabled($0) }
                            )
                        )
                        .labelsHidden()
                        .toggleStyle(BraveNalaToggleStyle(theme: theme))
                    }

                    BraveNalaRowDivider(theme: theme)

                    BraveNalaRow(title: "媒體路由 (Media Router)", theme: theme) {
                        Toggle(
                            "",
                            isOn: Binding(
                                get: { viewModel.mediaRouterEnabled },
                                set: { viewModel.setMediaRouterEnabled($0) }
                            )
                        )
                        .labelsHidden()
                        .toggleStyle(BraveNalaToggleStyle(theme: theme))
                    }
                }
            }
        }
    }

    private func chromeExtensionCardRow(_ record: ChromeExtensionRecord) -> some View {
        let isExpanded = expandedExtensionIDs.contains(record.id)
        let needsRestart = viewModel.requiresRestartToActivate(record)

        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 12) {
                chromeExtensionIconView(record)

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 8) {
                        Text(record.name)
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(theme.primaryText)
                            .lineLimit(1)

                        Text("v\(record.version)")
                            .font(.system(size: 11, weight: .medium).monospaced())
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(theme.accentPeriwinkle.opacity(0.15))
                            .foregroundStyle(theme.accentPeriwinkle)
                            .clipShape(Capsule())

                        if needsRestart {
                            Text("重啟後生效")
                                .font(.system(size: 10.5, weight: .medium))
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2)
                                .background(theme.dropdownBackground)
                                .foregroundStyle(theme.secondaryText)
                                .clipShape(Capsule())
                        }
                    }

                    if !record.description.isEmpty {
                        Text(record.description)
                            .font(.system(size: 12.5))
                            .foregroundStyle(theme.secondaryText)
                            .lineLimit(isExpanded ? nil : 2)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                Spacer(minLength: 10)

                Button {
                    viewModel.setChromeExtensionPinnedToToolbar(!record.isPinnedToToolbar, id: record.id)
                } label: {
                    Image(systemName: record.isPinnedToToolbar ? "pin.fill" : "pin")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(record.isPinnedToToolbar ? theme.accentPeriwinkle : theme.secondaryText)
                        .frame(width: 30, height: 30)
                        .background(
                            Circle()
                                .fill(record.isPinnedToToolbar ? theme.accentPeriwinkle.opacity(0.14) : Color.clear)
                        )
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .help(record.isPinnedToToolbar ? "從工具列取消釘選" : "釘選至工具列")

                BraveNalaOutlineButton(title: isExpanded ? "收合" : "詳細", theme: theme) {
                    if isExpanded {
                        expandedExtensionIDs.remove(record.id)
                    } else {
                        expandedExtensionIDs.insert(record.id)
                    }
                }

                BraveNalaOutlineButton(title: "移除", tint: .red, theme: theme) {
                    expandedExtensionIDs.remove(record.id)
                    viewModel.removeChromeExtension(id: record.id)
                }

                Toggle(
                    "",
                    isOn: Binding(
                        get: { record.isEnabled },
                        set: { viewModel.setChromeExtensionEnabled($0, id: record.id) }
                    )
                )
                .labelsHidden()
                .toggleStyle(BraveNalaToggleStyle(theme: theme))
            }

            if isExpanded {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 10) {
                        Text("釘選至工具列")
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(theme.primaryText)

                        Spacer(minLength: 8)

                        Toggle(
                            "",
                            isOn: Binding(
                                get: { record.isPinnedToToolbar },
                                set: { viewModel.setChromeExtensionPinnedToToolbar($0, id: record.id) }
                            )
                        )
                        .labelsHidden()
                        .toggleStyle(BraveNalaToggleStyle(theme: theme))
                    }

                    HStack(spacing: 14) {
                        Text("ID：\(record.id)")
                            .font(.system(size: 11.5).monospaced())
                            .foregroundStyle(theme.secondaryText)
                            .textSelection(.enabled)

                        Text("Manifest V\(record.manifestVersion)")
                            .font(.system(size: 11.5))
                            .foregroundStyle(theme.secondaryText)
                    }

                    Text(record.installPath)
                        .font(.system(size: 11.5).monospaced())
                        .foregroundStyle(theme.secondaryText.opacity(0.85))
                        .lineLimit(1)
                        .truncationMode(.middle)

                    if !record.permissions.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("權限")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(theme.primaryText)

                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: 6) {
                                    ForEach(record.permissions, id: \.self) { perm in
                                        Text(localizedExtensionPermissionLabel(perm))
                                            .font(.system(size: 11))
                                            .padding(.horizontal, 8)
                                            .padding(.vertical, 3)
                                            .background(theme.dropdownBackground)
                                            .foregroundStyle(theme.secondaryText)
                                            .clipShape(Capsule())
                                            .overlay(
                                                Capsule()
                                                    .stroke(theme.cardBorder, lineWidth: 1)
                                            )
                                    }
                                }
                            }
                        }
                    }

                    if LanguageDownloadAutofillApplier.isActivePasswordManagerExtension(record) {
                        HStack(spacing: 10) {
                            Image(systemName: "key.fill")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(theme.accentPeriwinkle)

                            VStack(alignment: .leading, spacing: 2) {
                                Text("預設自動填入和密碼管理工具")
                                    .font(.system(size: 12.5, weight: .semibold))
                                    .foregroundStyle(theme.primaryText)
                                Text("取代瀏覽器原生的密碼、付款方式與聯絡資訊自動填入（變更隱私權相關設定）")
                                    .font(.system(size: 11.5))
                                    .foregroundStyle(theme.secondaryText)
                            }

                            Spacer(minLength: 8)

                            Toggle(
                                "",
                                isOn: Binding(
                                    get: { viewModel.defaultAutofillProviderMode == .extensionPreferred },
                                    set: { enabled in
                                        viewModel.setDefaultAutofillProviderMode(
                                            enabled ? .extensionPreferred : .browserBuiltIn
                                        )
                                    }
                                )
                            )
                            .labelsHidden()
                            .toggleStyle(BraveNalaToggleStyle(theme: theme))
                        }
                        .padding(.vertical, 4)
                    }

                    HStack(spacing: 8) {
                        BraveNalaOutlineButton(title: "重新載入", theme: theme) {
                            viewModel.reloadChromeExtension(id: record.id)
                        }

                        if let optionsURL = record.chromeExtensionURLString(relativePath: record.optionsPage) {
                            BraveNalaOutlineButton(title: "擴充功能選項", theme: theme) {
                                viewModel.openChromeExtensionURL(optionsURL)
                            }
                        }

                        if let storeURL = record.sourceStoreURL, !storeURL.isEmpty {
                            BraveNalaOutlineButton(title: "在商店中檢視", theme: theme) {
                                viewModel.openChromeExtensionURL(storeURL)
                            }
                        }
                    }
                }
                .padding(12)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(theme.dropdownBackground.opacity(0.55))
                )
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
    }

    @ViewBuilder
    private func chromeExtensionIconView(_ record: ChromeExtensionRecord) -> some View {
        let resolvedImage: NSImage? = {
            if let iconPath = record.iconPath, !iconPath.isEmpty {
                if let direct = NSImage(contentsOfFile: iconPath) {
                    return direct
                }
                if let relativeURL = record.resolvedLocalFileURL(relativePath: iconPath),
                   let relativeImage = NSImage(contentsOf: relativeURL)
                {
                    return relativeImage
                }
            }
            return nil
        }()

        if let resolvedImage {
            Image(nsImage: resolvedImage)
                .resizable()
                .interpolation(.high)
                .aspectRatio(contentMode: .fit)
                .frame(width: 32, height: 32)
                .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                .opacity(record.isEnabled ? 1.0 : 0.45)
        } else {
            ZStack {
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(theme.dropdownBackground)
                    .frame(width: 32, height: 32)
                Image(systemName: "puzzlepiece.extension")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(record.isEnabled ? theme.accentPeriwinkle : theme.secondaryText)
            }
        }
    }

    private func chooseUnpackedChromeExtensionFolder() {
        let panel = NSOpenPanel()
        panel.title = "選擇未封裝擴充功能資料夾"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let selectedURL = panel.url {
            _ = viewModel.loadUnpackedChromeExtension(from: selectedURL)
        }
    }

    private func extensionRecordRow(_ ext: LocalExtensionRecord) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 10) {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 8) {
                        Text(ext.name)
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(theme.primaryText)

                        Text("v\(ext.version)")
                            .font(.system(size: 11, weight: .medium).monospaced())
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(theme.accentPeriwinkle.opacity(0.15))
                            .foregroundStyle(theme.accentPeriwinkle)
                            .clipShape(Capsule())
                    }

                    if !ext.description.isEmpty {
                        Text(ext.description)
                            .font(.system(size: 12.5))
                            .foregroundStyle(theme.secondaryText)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    Text(ext.directoryPath)
                        .font(.system(size: 11.5).monospaced())
                        .foregroundStyle(theme.secondaryText.opacity(0.85))
                        .lineLimit(1)
                        .truncationMode(.middle)
                }

                Spacer(minLength: 10)

                Toggle(
                    "",
                    isOn: Binding(
                        get: { ext.isEnabled },
                        set: { _ in viewModel.toggleExtensionEnabled(id: ext.id) }
                    )
                )
                .labelsHidden()
                .toggleStyle(BraveNalaToggleStyle(theme: theme))

                BraveNalaOutlineButton(title: "移除", tint: .red, theme: theme) {
                    viewModel.removeExtension(id: ext.id)
                }
            }

            if !ext.permissions.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(ext.permissions, id: \.self) { perm in
                            Text(perm)
                                .font(.system(size: 11).monospaced())
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(theme.dropdownBackground)
                                .foregroundStyle(theme.secondaryText)
                                .clipShape(Capsule())
                                .overlay(
                                    Capsule()
                                        .stroke(theme.cardBorder, lineWidth: 1)
                                )
                        }
                    }
                }
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
    }

    // MARK: - Section 8: 自動填入和密碼 (.autofill) — Brave 1:1 Subpage Navigation + Bitwarden Default Takeover

    private var autofillSection: some View {
        VStack(alignment: .leading, spacing: 16) {
            if let error = viewModel.autofillErrorMessage {
                BraveNalaDismissibleAlertBanner(
                    kind: .error,
                    message: error,
                    theme: theme
                ) {
                    viewModel.dismissAutofillError()
                }
            }

            switch viewModel.autofillSubpage {
            case .overview:
                autofillOverviewPage
            case .passwords:
                autofillPasswordsSubpage
            case .payments:
                autofillPaymentsSubpage
            case .contactInfo:
                autofillContactInfoSubpage
            }
        }
    }

    /// Brave `brave://settings/autofill` top-level overview page.
    private var autofillOverviewPage: some View {
        VStack(alignment: .leading, spacing: 16) {
            // Default Autofill & Password Manager Provider Card (Bitwarden Takeover)
            autofillDefaultProviderStatusCard

            // Brave-aligned Navigation Card: 密碼管理工具 / 付款方式 / 聯絡資訊 / 在無痕式視窗中允許自動填入
            BraveNalaCard(theme: theme) {
                VStack(alignment: .leading, spacing: 0) {
                    autofillNavigationRow(
                        title: "密碼管理工具",
                        trailingBadge: viewModel.isAutofillControlledByExtension
                            ? (viewModel.controllingAutofillExtensionName ?? "擴充功能控制")
                            : (viewModel.savedPasswordMetadata.isEmpty ? nil : "\(viewModel.savedPasswordMetadata.count) 筆"),
                        trailingSymbol: "arrow.up.right.square"
                    ) {
                        withAnimation(.easeInOut(duration: 0.16)) {
                            viewModel.autofillSubpage = .passwords
                        }
                    }

                    BraveNalaRowDivider(theme: theme)

                    autofillNavigationRow(
                        title: "付款方式",
                        trailingBadge: viewModel.isAutofillControlledByExtension
                            ? (viewModel.controllingAutofillExtensionName ?? "擴充功能控制")
                            : (viewModel.savedPaymentMethodMetadata.isEmpty ? nil : "\(viewModel.savedPaymentMethodMetadata.count) 張"),
                        trailingSymbol: "chevron.right"
                    ) {
                        withAnimation(.easeInOut(duration: 0.16)) {
                            viewModel.autofillSubpage = .payments
                        }
                    }

                    BraveNalaRowDivider(theme: theme)

                    autofillNavigationRow(
                        title: "聯絡資訊",
                        trailingBadge: viewModel.isAutofillControlledByExtension
                            ? (viewModel.controllingAutofillExtensionName ?? "擴充功能控制")
                            : (viewModel.savedAddresses.isEmpty ? nil : "\(viewModel.savedAddresses.count) 筆"),
                        trailingSymbol: "chevron.right"
                    ) {
                        withAnimation(.easeInOut(duration: 0.16)) {
                            viewModel.autofillSubpage = .contactInfo
                        }
                    }

                    BraveNalaRowDivider(theme: theme)

                    BraveNalaRow(
                        title: "在無痕式視窗中允許自動填入",
                        subtitle: "可在無痕式視窗中讀取/自動填入一般視窗中的資訊",
                        theme: theme
                    ) {
                        Toggle(
                            "",
                            isOn: Binding(
                                get: { viewModel.allowAutofillInIncognito },
                                set: { viewModel.setAllowAutofillInIncognito($0) }
                            )
                        )
                        .labelsHidden()
                        .toggleStyle(BraveNalaToggleStyle(theme: theme))
                    }
                }
            }
        }
    }

    /// Top status/switcher card making Bitwarden (or an enabled password manager extension)
    /// the explicit default autofill & password manager replacing Chromium's native engine.
    private var autofillDefaultProviderStatusCard: some View {
        BraveNalaCard(theme: theme) {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .center, spacing: 12) {
                    if let ext = viewModel.activeDefaultAutofillExtension ?? viewModel.installedBitwardenExtension {
                        autofillExtensionSmallIcon(ext, size: 28)
                    } else {
                        ZStack {
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .fill(theme.accentPeriwinkle.opacity(0.16))
                                .frame(width: 28, height: 28)
                            Image(systemName: "checkmark.shield.fill")
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(theme.accentPeriwinkle)
                        }
                    }

                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 8) {
                            Text("預設自動填入和密碼管理工具")
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(theme.primaryText)

                            if viewModel.isAutofillControlledByExtension {
                                Text("已由擴充功能接管")
                                    .font(.system(size: 11, weight: .semibold))
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 2)
                                    .background(Color.green.opacity(0.16))
                                    .foregroundStyle(Color.green)
                                    .clipShape(Capsule())
                            } else {
                                Text("瀏覽器內建")
                                    .font(.system(size: 11, weight: .semibold))
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 2)
                                    .background(theme.dropdownBackground)
                                    .foregroundStyle(theme.secondaryText)
                                    .clipShape(Capsule())
                            }
                        }

                        if viewModel.isAutofillControlledByExtension,
                           let extName = viewModel.controllingAutofillExtensionName
                        {
                            Text("目前由「\(extName)」全面取代瀏覽器原生的密碼、付款方式與聯絡資訊自動填入。")
                                .font(.system(size: 12.5))
                                .foregroundStyle(theme.secondaryText)
                                .fixedSize(horizontal: false, vertical: true)
                        } else if let bw = viewModel.installedBitwardenExtension {
                            Text(
                                bw.isEnabled
                                    ? "已安裝 Bitwarden，可一鍵將其設為預設自動填入和密碼管理工具，避免原生下拉選單衝突。"
                                    : "Bitwarden 目前已停用，點擊右側按鈕可重新啟用並設為預設管理工具。"
                            )
                            .font(.system(size: 12.5))
                            .foregroundStyle(theme.secondaryText)
                            .fixedSize(horizontal: false, vertical: true)
                        } else {
                            Text("目前使用 Prism 內建鑰匙圈自動填入。安裝 Bitwarden 擴充功能後將自動接管成為預設管理工具。")
                                .font(.system(size: 12.5))
                                .foregroundStyle(theme.secondaryText)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }

                    Spacer(minLength: 10)

                    if viewModel.isAutofillControlledByExtension {
                        HStack(spacing: 8) {
                            autofillCapsuleButton(title: "管理", trailingSymbol: "arrow.up.right.square") {
                                viewModel.openControllingExtensionManagement()
                            }
                            autofillCapsuleButton(title: "停用") {
                                viewModel.disableExtensionAutofillControl()
                            }
                        }
                    } else if viewModel.installedBitwardenExtension != nil || viewModel.activeDefaultAutofillExtension != nil {
                        BraveNalaPrimaryButton(title: "設為預設", theme: theme) {
                            viewModel.enableExtensionAutofillControl()
                        }
                    } else {
                        autofillCapsuleButton(title: "安裝 Bitwarden", trailingSymbol: "arrow.up.right.square") {
                            viewModel.openBitwardenStoreInstall()
                        }
                    }
                }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)
        }
    }

    /// Brave `← 密碼管理工具` subpage (`prism://settings/passwords`).
    private var autofillPasswordsSubpage: some View {
        let isControlled = viewModel.isAutofillControlledByExtension
        return VStack(alignment: .leading, spacing: 16) {
            autofillSubpageHeader(title: "密碼管理工具")

            BraveNalaCard(theme: theme) {
                VStack(alignment: .leading, spacing: 0) {
                    BraveNalaRow(
                        title: "提示儲存密碼",
                        subtitle: "登入網站時詢問是否儲存帳號與密碼",
                        theme: theme
                    ) {
                        Toggle(
                            "",
                            isOn: Binding(
                                get: { isControlled ? false : viewModel.offerToSavePasswords },
                                set: { viewModel.setOfferToSavePasswords($0) }
                            )
                        )
                        .labelsHidden()
                        .disabled(isControlled)
                        .opacity(isControlled ? 0.5 : 1.0)
                        .toggleStyle(BraveNalaToggleStyle(theme: theme))
                    }

                    if isControlled {
                        extensionControlledAutofillBanner
                    }

                    BraveNalaRowDivider(theme: theme)

                    BraveNalaRow(
                        title: "自動登入",
                        subtitle: "使用已儲存的憑證自動登入網站",
                        theme: theme
                    ) {
                        Toggle(
                            "",
                            isOn: Binding(
                                get: { isControlled ? false : viewModel.autoSignInEnabled },
                                set: { viewModel.setAutoSignInEnabled($0) }
                            )
                        )
                        .labelsHidden()
                        .disabled(isControlled)
                        .opacity(isControlled ? 0.5 : 1.0)
                        .toggleStyle(BraveNalaToggleStyle(theme: theme))
                    }

                    if isControlled,
                       let ext = viewModel.activeDefaultAutofillExtension,
                       let vaultURL = ext.chromeExtensionURLString(relativePath: ext.effectivePopupPath)
                    {
                        BraveNalaRowDivider(theme: theme)
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("開啟 \(viewModel.controllingAutofillExtensionName ?? ext.name)")
                                    .font(.system(size: 13.5, weight: .medium))
                                    .foregroundStyle(theme.primaryText)
                                Text("檢視、新增與管理所有密碼及通行密鑰（Passkeys）")
                                    .font(.system(size: 12))
                                    .foregroundStyle(theme.secondaryText)
                            }
                            Spacer()
                            autofillCapsuleButton(title: "開啟密碼庫", trailingSymbol: "arrow.up.right.square") {
                                viewModel.openChromeExtensionURL(vaultURL)
                            }
                        }
                        .padding(.horizontal, 20)
                        .padding(.vertical, 14)
                    }
                }
            }

            // Built-in Keychain Password Store Card
            BraveNalaCard(theme: theme) {
                VStack(alignment: .leading, spacing: 0) {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("本機鑰匙圈新增密碼")
                            .font(.system(size: 13.5, weight: .semibold))
                            .foregroundStyle(theme.primaryText)

                        HStack(spacing: 8) {
                            BraveNalaTextField(
                                placeholder: "網站（例如 https://github.com）",
                                text: $newPasswordOrigin,
                                theme: theme
                            )
                            BraveNalaTextField(
                                placeholder: "帳號或 Email",
                                text: $newPasswordUsername,
                                theme: theme
                            )
                        }

                        HStack(spacing: 8) {
                            BraveNalaSecureField(
                                placeholder: "密碼",
                                text: $newPasswordSecret,
                                theme: theme
                            )

                            BraveNalaPrimaryButton(
                                title: "新增",
                                isDisabled: newPasswordOrigin.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                    || newPasswordUsername.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                    || newPasswordSecret.isEmpty,
                                theme: theme
                            ) {
                                if viewModel.saveWebsitePassword(
                                    origin: newPasswordOrigin,
                                    username: newPasswordUsername,
                                    password: newPasswordSecret
                                ) != nil {
                                    newPasswordOrigin = ""
                                    newPasswordUsername = ""
                                    newPasswordSecret = ""
                                }
                            }
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.vertical, 14)

                    BraveNalaRowDivider(theme: theme)

                    Text("已儲存的密碼（\(viewModel.savedPasswordMetadata.count)）")
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(theme.primaryText)
                        .padding(.horizontal, 20)
                        .padding(.vertical, 12)

                    if viewModel.savedPasswordMetadata.isEmpty {
                        BraveNalaRowDivider(theme: theme)
                        Text("尚未在本機鑰匙圈儲存任何密碼。")
                            .font(.system(size: 12.5))
                            .foregroundStyle(theme.secondaryText)
                            .padding(.horizontal, 20)
                            .padding(.vertical, 14)
                    } else {
                        ForEach(viewModel.savedPasswordMetadata) { item in
                            BraveNalaRowDivider(theme: theme)
                            savedPasswordRow(item)
                        }
                    }
                }
            }
        }
    }

    /// Brave 1:1 `← 付款方式` subpage (`prism://settings/payments`).
    private var autofillPaymentsSubpage: some View {
        let isControlled = viewModel.isAutofillControlledByExtension
        return VStack(alignment: .leading, spacing: 16) {
            autofillSubpageHeader(title: "付款方式")

            BraveNalaCard(theme: theme) {
                VStack(alignment: .leading, spacing: 0) {
                    BraveNalaRow(
                        title: "儲存及填入付款方式",
                        subtitle: "在付款表單中填入已儲存的付款方式",
                        theme: theme
                    ) {
                        Toggle(
                            "",
                            isOn: Binding(
                                get: { isControlled ? false : viewModel.paymentAutofillEnabled },
                                set: { viewModel.setPaymentAutofillEnabled($0) }
                            )
                        )
                        .labelsHidden()
                        .disabled(isControlled)
                        .opacity(isControlled ? 0.5 : 1.0)
                        .toggleStyle(BraveNalaToggleStyle(theme: theme))
                    }

                    if isControlled {
                        extensionControlledAutofillBanner
                    }

                    BraveNalaRowDivider(theme: theme)

                    BraveNalaRow(
                        title: "先驗證身分再自動填入付款方式",
                        subtitle: "使用自動填入功能付款時，建議一律使用指紋、臉孔或其他螢幕鎖定功能驗證，多添一層防護",
                        theme: theme
                    ) {
                        Toggle(
                            "",
                            isOn: Binding(
                                get: { viewModel.requireAuthBeforePaymentAutofill },
                                set: { viewModel.setRequireAuthBeforePaymentAutofill($0) }
                            )
                        )
                        .labelsHidden()
                        .toggleStyle(BraveNalaToggleStyle(theme: theme))
                    }

                    BraveNalaRowDivider(theme: theme)

                    BraveNalaRow(
                        title: "儲存安全碼",
                        subtitle: "儲存信用卡驗證碼可加快結帳速度",
                        theme: theme
                    ) {
                        Toggle(
                            "",
                            isOn: Binding(
                                get: { viewModel.savePaymentSecurityCodes },
                                set: { viewModel.setSavePaymentSecurityCodes($0) }
                            )
                        )
                        .labelsHidden()
                        .toggleStyle(BraveNalaToggleStyle(theme: theme))
                    }

                    BraveNalaRowDivider(theme: theme)

                    BraveNalaRow(
                        title: "允許網站檢查是否有已儲存的付款方式",
                        theme: theme
                    ) {
                        Toggle(
                            "",
                            isOn: Binding(
                                get: { viewModel.allowSitesToCheckPaymentMethods },
                                set: { viewModel.setAllowSitesToCheckPaymentMethods($0) }
                            )
                        )
                        .labelsHidden()
                        .toggleStyle(BraveNalaToggleStyle(theme: theme))
                    }
                }
            }

            // Saved Payment Methods Card (Keychain-backed PAN/CVC, metadata-only in UserDefaults)
            BraveNalaCard(theme: theme) {
                VStack(alignment: .leading, spacing: 0) {
                    HStack {
                        Text("付款方式")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(theme.primaryText)

                        Spacer(minLength: 10)

                        autofillCapsuleButton(title: isAddPaymentExpanded ? "取消" : "新增") {
                            withAnimation(.easeInOut(duration: 0.16)) {
                                isAddPaymentExpanded.toggle()
                            }
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.vertical, 14)

                    if isAddPaymentExpanded {
                        BraveNalaRowDivider(theme: theme)
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(spacing: 8) {
                                BraveNalaTextField(
                                    placeholder: "持卡人姓名",
                                    text: $paymentCardholderName,
                                    theme: theme
                                )
                                BraveNalaTextField(
                                    placeholder: "別稱（選填，例如 商務卡）",
                                    text: $paymentCardNickname,
                                    theme: theme
                                )
                            }
                            BraveNalaSecureField(
                                placeholder: "卡號（僅加密儲存於 macOS 鑰匙圈）",
                                text: $paymentCardNumber,
                                theme: theme
                            )
                            HStack(spacing: 8) {
                                BraveNalaTextField(
                                    placeholder: "月 (MM)",
                                    text: $paymentExpiryMonth,
                                    theme: theme
                                )
                                BraveNalaTextField(
                                    placeholder: "年 (YYYY)",
                                    text: $paymentExpiryYear,
                                    theme: theme
                                )
                                if viewModel.savePaymentSecurityCodes {
                                    BraveNalaSecureField(
                                        placeholder: "安全碼 (選填)",
                                        text: $paymentSecurityCode,
                                        theme: theme
                                    )
                                }
                                BraveNalaPrimaryButton(
                                    title: "儲存",
                                    isDisabled: paymentCardNumber.filter(\.isNumber).count < 12,
                                    theme: theme
                                ) {
                                    let month = Int(paymentExpiryMonth.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
                                    let year = Int(paymentExpiryYear.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
                                    if viewModel.savePaymentMethod(
                                        cardholderName: paymentCardholderName,
                                        cardNumber: paymentCardNumber,
                                        expiryMonth: month,
                                        expiryYear: year,
                                        nickname: paymentCardNickname,
                                        securityCode: paymentSecurityCode
                                    ) != nil {
                                        paymentCardNickname = ""
                                        paymentCardholderName = ""
                                        paymentCardNumber = ""
                                        paymentExpiryMonth = ""
                                        paymentExpiryYear = ""
                                        paymentSecurityCode = ""
                                        isAddPaymentExpanded = false
                                    }
                                }
                            }
                        }
                        .padding(.horizontal, 20)
                        .padding(.vertical, 14)
                    }

                    if viewModel.savedPaymentMethodMetadata.isEmpty {
                        Text("已儲存的付款方式會顯示在這裡")
                            .font(.system(size: 13))
                            .foregroundStyle(theme.secondaryText)
                            .padding(.horizontal, 20)
                            .padding(.bottom, 16)
                    } else {
                        ForEach(viewModel.savedPaymentMethodMetadata) { card in
                            BraveNalaRowDivider(theme: theme)
                            savedPaymentMethodRow(card)
                        }
                    }
                }
            }
        }
    }

    /// Brave 1:1 `← 聯絡資訊` subpage (`prism://settings/contactInfo`).
    private var autofillContactInfoSubpage: some View {
        let isControlled = viewModel.isAutofillControlledByExtension
        return VStack(alignment: .leading, spacing: 16) {
            autofillSubpageHeader(title: "聯絡資訊")

            BraveNalaCard(theme: theme) {
                VStack(alignment: .leading, spacing: 0) {
                    BraveNalaRow(
                        title: "儲存及填入地址",
                        subtitle: "包括電話號碼、電子郵件地址和運送地址等資訊",
                        theme: theme
                    ) {
                        Toggle(
                            "",
                            isOn: Binding(
                                get: { isControlled ? false : viewModel.autofillAddressesEnabled },
                                set: { viewModel.setAutofillAddressesEnabled($0) }
                            )
                        )
                        .labelsHidden()
                        .disabled(isControlled)
                        .opacity(isControlled ? 0.5 : 1.0)
                        .toggleStyle(BraveNalaToggleStyle(theme: theme))
                    }

                    if isControlled {
                        extensionControlledAutofillBanner
                    }
                }
            }

            BraveNalaCard(theme: theme) {
                VStack(alignment: .leading, spacing: 0) {
                    HStack {
                        Text("地址")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(theme.primaryText)

                        Spacer(minLength: 10)

                        autofillCapsuleButton(title: isAddAddressExpanded ? "取消" : "新增") {
                            withAnimation(.easeInOut(duration: 0.16)) {
                                isAddAddressExpanded.toggle()
                            }
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.vertical, 14)

                    if isAddAddressExpanded {
                        BraveNalaRowDivider(theme: theme)
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(spacing: 8) {
                                BraveNalaTextField(placeholder: "姓名", text: $addressFullName, theme: theme)
                                BraveNalaTextField(placeholder: "電話", text: $addressPhone, theme: theme)
                            }
                            BraveNalaTextField(placeholder: "街道地址", text: $addressStreet, theme: theme)
                            HStack(spacing: 8) {
                                BraveNalaTextField(placeholder: "城市", text: $addressCity, theme: theme)
                                BraveNalaTextField(placeholder: "郵遞區號", text: $addressPostalCode, theme: theme)
                            }
                            HStack(spacing: 8) {
                                BraveNalaTextField(placeholder: "電子郵件", text: $addressEmail, theme: theme)
                                BraveNalaPrimaryButton(title: "儲存", theme: theme) {
                                    if viewModel.saveAddress(
                                        fullName: addressFullName,
                                        street: addressStreet,
                                        city: addressCity,
                                        postalCode: addressPostalCode,
                                        phone: addressPhone,
                                        email: addressEmail
                                    ) != nil {
                                        addressFullName = ""
                                        addressStreet = ""
                                        addressCity = ""
                                        addressPostalCode = ""
                                        addressPhone = ""
                                        addressEmail = ""
                                        isAddAddressExpanded = false
                                    }
                                }
                            }
                        }
                        .padding(.horizontal, 20)
                        .padding(.vertical, 14)
                    }

                    if viewModel.savedAddresses.isEmpty {
                        Text("你所儲存的地址會顯示在這裡")
                            .font(.system(size: 13))
                            .foregroundStyle(theme.secondaryText)
                            .padding(.horizontal, 20)
                            .padding(.bottom, 16)
                    } else {
                        ForEach(viewModel.savedAddresses) { address in
                            BraveNalaRowDivider(theme: theme)
                            HStack(alignment: .center, spacing: 12) {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(address.fullName.isEmpty ? address.street : address.fullName)
                                        .font(.system(size: 13.5, weight: .semibold))
                                        .foregroundStyle(theme.primaryText)

                                    let lineParts = [address.postalCode, address.city, address.street]
                                        .filter { !$0.isEmpty }
                                    if !lineParts.isEmpty {
                                        Text(lineParts.joined(separator: " "))
                                            .font(.system(size: 12.5))
                                            .foregroundStyle(theme.secondaryText)
                                    }

                                    let contactParts = [address.phone, address.email].filter { !$0.isEmpty }
                                    if !contactParts.isEmpty {
                                        Text(contactParts.joined(separator: " · "))
                                            .font(.system(size: 12))
                                            .foregroundStyle(theme.secondaryText.opacity(0.85))
                                    }
                                }

                                Spacer()

                                BraveNalaOutlineButton(title: "移除", tint: .red, theme: theme) {
                                    viewModel.removeAddress(id: address.id)
                                }
                            }
                            .padding(.horizontal, 20)
                            .padding(.vertical, 12)
                        }
                    }
                }
            }
        }
    }

    /// Brave-style subpage back navigation header (`← 付款方式` / `← 聯絡資訊` / `← 密碼管理工具`).
    private func autofillSubpageHeader(title: String) -> some View {
        HStack(spacing: 12) {
            Button {
                withAnimation(.easeInOut(duration: 0.16)) {
                    viewModel.hideAllRevealedPasswords()
                    viewModel.hideAllRevealedPaymentCards()
                    viewModel.autofillSubpage = .overview
                }
            } label: {
                ZStack {
                    Circle()
                        .stroke(theme.cardBorder, lineWidth: 1)
                        .frame(width: 30, height: 30)
                    Image(systemName: "arrow.left")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(theme.primaryText)
                }
            }
            .buttonStyle(.plain)
            .help("返回自動填入和密碼")

            Text(title)
                .font(typographyScale.font(size: 17, weight: .bold))
                .foregroundStyle(theme.primaryText)

            Spacer()
        }
    }

    /// Brave-style navigation list row inside `自動填入和密碼`.
    private func autofillNavigationRow(
        title: String,
        trailingBadge: String?,
        trailingSymbol: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Text(title)
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(theme.primaryText)

                Spacer(minLength: 10)

                if let trailingBadge, !trailingBadge.isEmpty {
                    Text(trailingBadge)
                        .font(.system(size: 12))
                        .foregroundStyle(theme.secondaryText)
                }

                Image(systemName: trailingSymbol)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(theme.secondaryText)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 15)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    /// Brave 1:1 "這項設定目前受「Bitwarden 密碼管理工具」控制" banner with `管理 ↗` and `停用` pill buttons.
    private var extensionControlledAutofillBanner: some View {
        let extName = viewModel.controllingAutofillExtensionName ?? "密碼管理工具"
        return HStack(spacing: 10) {
            if let ext = viewModel.activeDefaultAutofillExtension {
                autofillExtensionSmallIcon(ext, size: 18)
            } else {
                Image(systemName: "checkmark.shield.fill")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(theme.accentPeriwinkle)
            }

            Text("這項設定目前受「\(extName)」控制")
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(theme.primaryText)
                .fixedSize(horizontal: false, vertical: true)

            Spacer(minLength: 10)

            autofillCapsuleButton(title: "管理", trailingSymbol: "arrow.up.right.square") {
                viewModel.openControllingExtensionManagement()
            }

            autofillCapsuleButton(title: "停用") {
                viewModel.disableExtensionAutofillControl()
            }
        }
        .padding(.horizontal, 20)
        .padding(.bottom, 14)
        .padding(.top, 2)
    }

    private func autofillCapsuleButton(
        title: String,
        trailingSymbol: String? = nil,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Text(title)
                    .font(.system(size: 12.5, weight: .medium))
                if let trailingSymbol {
                    Image(systemName: trailingSymbol)
                        .font(.system(size: 11, weight: .medium))
                }
            }
            .foregroundStyle(theme.primaryText)
            .padding(.horizontal, 14)
            .padding(.vertical, 6)
            .background(
                Capsule()
                    .fill(theme.dropdownBackground.opacity(0.65))
            )
            .overlay(
                Capsule()
                    .stroke(theme.cardBorder, lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private func autofillExtensionSmallIcon(_ record: ChromeExtensionRecord, size: CGFloat) -> some View {
        let resolvedImage: NSImage? = {
            if let iconPath = record.iconPath, !iconPath.isEmpty {
                if let direct = NSImage(contentsOfFile: iconPath) {
                    return direct
                }
                if let relativeURL = record.resolvedLocalFileURL(relativePath: iconPath),
                   let relativeImage = NSImage(contentsOfFile: relativeURL.path)
                {
                    return relativeImage
                }
            }
            return nil
        }()

        if let resolvedImage {
            Image(nsImage: resolvedImage)
                .resizable()
                .interpolation(.high)
                .aspectRatio(contentMode: .fit)
                .frame(width: size, height: size)
                .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
        } else {
            Image(systemName: "checkmark.shield.fill")
                .font(.system(size: size * 0.8, weight: .semibold))
                .foregroundStyle(theme.accentPeriwinkle)
                .frame(width: size, height: size)
        }
    }

    private func savedPaymentMethodRow(_ card: SavedPaymentMethodMetadata) -> some View {
        let revealed = viewModel.revealedCardNumberByID[card.id]
        let displayLabel = card.nickname.isEmpty ? "\(card.brand) •••• \(card.last4)" : "\(card.nickname)（\(card.brand) •••• \(card.last4)）"

        return HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text(displayLabel)
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(theme.primaryText)

                HStack(spacing: 8) {
                    Text(card.cardholderName)
                    Text("·")
                    Text("到期日 \(card.formattedExpiry)")
                    if card.hasCvcStored {
                        Text("· 已加密儲存安全碼")
                    }
                }
                .font(.system(size: 12))
                .foregroundStyle(theme.secondaryText)

                if let revealed {
                    Text(revealed)
                        .font(.system(size: 12.5).monospaced())
                        .foregroundStyle(theme.accentPeriwinkle)
                        .textSelection(.enabled)
                }
            }

            Spacer(minLength: 8)

            if revealed != nil {
                BraveNalaOutlineButton(title: "隱藏", theme: theme) {
                    viewModel.hideRevealedPaymentCard(id: card.id)
                }
            } else {
                BraveNalaOutlineButton(
                    title: "檢視卡號",
                    isDisabled: viewModel.isAuthenticating,
                    theme: theme
                ) {
                    Task {
                        _ = await viewModel.revealPaymentMethodCardNumber(id: card.id)
                    }
                }
            }

            BraveNalaOutlineButton(title: "移除", tint: .red, theme: theme) {
                _ = viewModel.deletePaymentMethod(id: card.id)
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
    }

    private func localizedExtensionPermissionLabel(_ raw: String) -> String {
        switch raw.lowercased() {
        case "privacy":
            return "變更隱私權相關設定 (privacy)"
        case "tabs":
            return "讀取瀏覽紀錄與分頁 (tabs)"
        case "notifications":
            return "顯示通知 (notifications)"
        case "clipboardread", "clipboardwrite":
            return "讀取及修改剪貼簿 (\(raw))"
        case "nativemessaging":
            return "與合作原生應用程式建立連線 (nativeMessaging)"
        case "storage", "unlimitedstorage":
            return "本機儲存資料 (\(raw))"
        default:
            return raw
        }
    }

    private func savedPasswordRow(_ item: SavedPasswordMetadata) -> some View {
        let revealed = viewModel.revealedPasswordByID[item.id]
        let justCopied = copiedPasswordID == item.id

        return HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text(item.origin)
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(theme.primaryText)
                Text(item.username)
                    .font(.system(size: 12.5))
                    .foregroundStyle(theme.secondaryText)
                Text(revealed ?? "••••••••••••")
                    .font(.system(size: 12.5).monospaced())
                    .foregroundStyle(revealed != nil ? theme.accentPeriwinkle : theme.secondaryText)
                    .textSelection(.enabled)
            }

            Spacer(minLength: 8)

            if revealed != nil {
                BraveNalaOutlineButton(title: "隱藏", theme: theme) {
                    viewModel.hideRevealedPassword(id: item.id)
                }
            } else {
                BraveNalaOutlineButton(
                    title: "檢視",
                    isDisabled: viewModel.isAuthenticating,
                    theme: theme
                ) {
                    Task {
                        _ = await viewModel.revealWebsitePassword(id: item.id)
                    }
                }
            }

            BraveNalaOutlineButton(
                title: justCopied ? "✓ 已複製" : "複製",
                isDisabled: viewModel.isAuthenticating,
                theme: theme
            ) {
                Task {
                    if await viewModel.copyWebsitePassword(id: item.id) {
                        copiedPasswordID = item.id
                        try? await Task.sleep(nanoseconds: 1_500_000_000)
                        if copiedPasswordID == item.id {
                            copiedPasswordID = nil
                        }
                    }
                }
            }

            BraveNalaOutlineButton(title: "刪除", tint: .red, theme: theme) {
                _ = viewModel.deleteWebsitePassword(id: item.id)
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
    }

    // MARK: - Section 9: 語言 (.languages)

    private var languagesSection: some View {
        let availableToAdd = BrowserLanguageOption.catalog.filter { option in
            !viewModel.preferredLanguages.contains { $0.caseInsensitiveCompare(option.code) == .orderedSame }
        }

        return VStack(alignment: .leading, spacing: 16) {
            // Card 1: Interface Display Language
            BraveNalaCard(theme: theme) {
                BraveNalaRow(
                    title: "介面顯示語言",
                    subtitle: "切換瀏覽器選單與設定介面語言",
                    theme: theme
                ) {
                    BraveNalaSelectDropdown(
                        options: InterfaceDisplayLanguage.allCases.map {
                            BraveDropdownOption(value: $0, title: $0.displayName)
                        },
                        selection: viewModel.interfaceDisplayLanguage,
                        theme: theme
                    ) { language in
                        viewModel.setInterfaceDisplayLanguage(language)
                    }
                }
            }

            // Card 2: Preferred Website Languages
            BraveNalaCard(theme: theme) {
                VStack(alignment: .leading, spacing: 0) {
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("偏好的網站語言")
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(theme.primaryText)
                            Text("網站將依此順序顯示內容")
                                .font(.system(size: 12.5))
                                .foregroundStyle(theme.secondaryText)
                        }

                        Spacer(minLength: 8)

                        if !availableToAdd.isEmpty {
                            BraveNalaOutlineMenuButton(
                                title: "新增語言",
                                entries: availableToAdd.map { option in
                                    NativeMenuEntry(
                                        title: "\(option.localizedName) (\(option.code))",
                                        isSelected: false
                                    ) {
                                        viewModel.addPreferredLanguage(option.code)
                                    }
                                },
                                theme: theme
                            )
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.vertical, 16)

                    ForEach(Array(viewModel.preferredLanguages.enumerated()), id: \.element) { index, code in
                        BraveNalaRowDivider(theme: theme)
                        HStack(spacing: 12) {
                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 8) {
                                    Text(BrowserLanguageOption.displayName(for: code))
                                        .font(.system(size: 13.5, weight: .medium))
                                        .foregroundStyle(theme.primaryText)

                                    if index == 0 {
                                        Text("預設")
                                            .font(.system(size: 11, weight: .semibold))
                                            .padding(.horizontal, 8)
                                            .padding(.vertical, 2)
                                            .background(theme.accentPeriwinkle.opacity(0.16))
                                            .foregroundStyle(theme.accentPeriwinkle)
                                            .clipShape(Capsule())
                                    }
                                }

                                Text(code)
                                    .font(.system(size: 11.5).monospaced())
                                    .foregroundStyle(theme.secondaryText)
                            }

                            Spacer(minLength: 8)

                            if index > 0 {
                                BraveNalaOutlineButton(title: "移至頂端", theme: theme) {
                                    viewModel.movePreferredLanguageToTop(code)
                                }
                            }

                            BraveNalaOutlineButton(
                                title: "移除",
                                tint: .red,
                                isDisabled: viewModel.preferredLanguages.count <= 1,
                                theme: theme
                            ) {
                                viewModel.removePreferredLanguage(code)
                            }
                        }
                        .padding(.horizontal, 20)
                        .padding(.vertical, 12)
                    }
                }
            }

            // Card 3: Spell Check & Translation
            BraveNalaCard(theme: theme) {
                VStack(spacing: 0) {
                    BraveNalaRow(title: "詢問是否翻譯非慣用語言的網頁", theme: theme) {
                        Toggle(
                            "",
                            isOn: Binding(
                                get: { viewModel.offerPageTranslation },
                                set: { viewModel.setOfferPageTranslation($0) }
                            )
                        )
                        .labelsHidden()
                        .toggleStyle(BraveNalaToggleStyle(theme: theme))
                    }

                    BraveNalaRowDivider(theme: theme)

                    BraveNalaRow(title: "拼字檢查", theme: theme) {
                        Toggle(
                            "",
                            isOn: Binding(
                                get: { viewModel.spellCheckEnabled },
                                set: { viewModel.setSpellCheckEnabled($0) }
                            )
                        )
                        .labelsHidden()
                        .toggleStyle(BraveNalaToggleStyle(theme: theme))
                    }
                }
            }
        }
    }

    // MARK: - Section 10: 下載 (.downloads)

    private var downloadsSection: some View {
        VStack(alignment: .leading, spacing: 16) {
            if let error = viewModel.downloadsErrorMessage {
                BraveNalaDismissibleAlertBanner(
                    kind: .error,
                    message: error,
                    theme: theme
                ) {
                    viewModel.dismissDownloadsError()
                }
            }

            BraveNalaCard(theme: theme) {
                VStack(spacing: 0) {
                    HStack(alignment: .center, spacing: 14) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("位置")
                                .font(.system(size: 14, weight: .medium))
                                .foregroundStyle(theme.primaryText)
                            Text(viewModel.downloadDirectoryPath)
                                .font(.system(size: 12.5).monospaced())
                                .foregroundStyle(theme.secondaryText)
                                .lineLimit(2)
                                .truncationMode(.middle)
                                .textSelection(.enabled)
                        }

                        Spacer(minLength: 10)

                        BraveNalaOutlineButton(title: "變更", theme: theme) {
                            chooseDownloadDirectory()
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.vertical, 15)

                    BraveNalaRowDivider(theme: theme)

                    BraveNalaRow(title: "下載前詢問每個檔案的儲存位置", theme: theme) {
                        Toggle(
                            "",
                            isOn: Binding(
                                get: { viewModel.askWhereToSaveBeforeDownload },
                                set: { viewModel.setAskWhereToSaveBeforeDownload($0) }
                            )
                        )
                        .labelsHidden()
                        .toggleStyle(BraveNalaToggleStyle(theme: theme))
                    }

                    BraveNalaRowDivider(theme: theme)

                    BraveNalaRow(title: "下載項目", theme: theme) {
                        BraveNalaOutlineButton(title: "開啟下載清單", theme: theme) {
                            viewModel.openDownloadsPage()
                        }
                    }
                }
            }
        }
    }

    private func chooseDownloadDirectory() {
        let panel = NSOpenPanel()
        panel.title = "選擇下載資料夾"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = URL(fileURLWithPath: viewModel.downloadDirectoryPath, isDirectory: true)
        if panel.runModal() == .OK, let selectedURL = panel.url {
            _ = viewModel.setDownloadDirectoryPath(selectedURL.path)
        }
    }

    // MARK: - Section 11: 無障礙設定 (.accessibility)

    private var accessibilitySection: some View {
        VStack(alignment: .leading, spacing: 16) {
            BraveNalaCard(theme: theme) {
                VStack(spacing: 0) {
                    BraveNalaRow(title: "頁面縮放", theme: theme) {
                        BraveNalaSelectDropdown(
                            options: BrowserPreferencesStore.supportedZoomPercents.map {
                                BraveDropdownOption(value: $0, title: "\($0)%")
                            },
                            selection: viewModel.defaultPageZoomPercent,
                            theme: theme
                        ) { zoom in
                            viewModel.setDefaultPageZoomPercent(zoom)
                        }
                    }

                    BraveNalaRowDivider(theme: theme)

                    BraveNalaRow(title: "高對比模式", theme: theme) {
                        Toggle(
                            "",
                            isOn: Binding(
                                get: { viewModel.highContrastEnabled },
                                set: { viewModel.setHighContrastEnabled($0) }
                            )
                        )
                        .labelsHidden()
                        .toggleStyle(BraveNalaToggleStyle(theme: theme))
                    }

                    BraveNalaRowDivider(theme: theme)

                    BraveNalaRow(title: "減少動態效果", theme: theme) {
                        Toggle(
                            "",
                            isOn: Binding(
                                get: { viewModel.respectReduceMotion },
                                set: { viewModel.setRespectReduceMotion($0) }
                            )
                        )
                        .labelsHidden()
                        .toggleStyle(BraveNalaToggleStyle(theme: theme))
                    }

                    BraveNalaRowDivider(theme: theme)

                    BraveNalaRow(title: "強調鍵盤焦點框", theme: theme) {
                        Toggle(
                            "",
                            isOn: Binding(
                                get: { viewModel.highlightKeyboardFocus },
                                set: { viewModel.setHighlightKeyboardFocus($0) }
                            )
                        )
                        .labelsHidden()
                        .toggleStyle(BraveNalaToggleStyle(theme: theme))
                    }

                    BraveNalaRowDivider(theme: theme)

                    BraveNalaRow(title: "使用文字游標瀏覽網頁", theme: theme) {
                        Toggle(
                            "",
                            isOn: Binding(
                                get: { viewModel.caretBrowsingEnabled },
                                set: { viewModel.setCaretBrowsingEnabled($0) }
                            )
                        )
                        .labelsHidden()
                        .toggleStyle(BraveNalaToggleStyle(theme: theme))
                    }

                    BraveNalaRowDivider(theme: theme)

                    BraveNalaRow(title: "即時輔助字幕", theme: theme) {
                        Toggle(
                            "",
                            isOn: Binding(
                                get: { viewModel.liveCaptionsEnabled },
                                set: { viewModel.setLiveCaptionsEnabled($0) }
                            )
                        )
                        .labelsHidden()
                        .toggleStyle(BraveNalaToggleStyle(theme: theme))
                    }

                    BraveNalaRowDivider(theme: theme)

                    BraveNalaRow(title: "輔助字幕大小", theme: theme) {
                        BraveNalaSelectDropdown(
                            options: CaptionTextSize.allCases.map {
                                BraveDropdownOption(value: $0, title: $0.displayName)
                            },
                            selection: viewModel.captionTextSize,
                            theme: theme
                        ) { size in
                            viewModel.setCaptionTextSize(size)
                        }
                    }

                    BraveNalaRowDivider(theme: theme)

                    BraveNalaRow(title: "網頁最小字型大小", theme: theme) {
                        BraveNalaSelectDropdown(
                            options: BrowserPreferencesStore.supportedMinimumFontSizesPt.map {
                                BraveDropdownOption(value: $0, title: "\($0) pt")
                            },
                            selection: viewModel.minimumFontSizePt,
                            theme: theme
                        ) { size in
                            viewModel.setMinimumFontSizePt(size)
                        }
                    }
                }
            }
        }
    }

    // MARK: - Section 12: 系統 (.system)

    private var systemSection: some View {
        VStack(alignment: .leading, spacing: 16) {
            // Card 1: Background Execution, Hardware Acceleration & System Proxy
            BraveNalaCard(theme: theme) {
                VStack(spacing: 0) {
                    BraveNalaRow(title: "關閉瀏覽器後繼續執行背景應用程式", theme: theme) {
                        Toggle(
                            "",
                            isOn: Binding(
                                get: { viewModel.continueRunningInBackground },
                                set: { viewModel.setContinueRunningInBackground($0) }
                            )
                        )
                        .labelsHidden()
                        .toggleStyle(BraveNalaToggleStyle(theme: theme))
                    }

                    BraveNalaRowDivider(theme: theme)

                    BraveNalaRow(
                        title: "在可用時使用硬體加速",
                        subtitle: "重新啟動後生效",
                        theme: theme
                    ) {
                        Toggle(
                            "",
                            isOn: Binding(
                                get: { viewModel.hardwareAccelerationEnabled },
                                set: { viewModel.setHardwareAccelerationEnabled($0) }
                            )
                        )
                        .labelsHidden()
                        .toggleStyle(BraveNalaToggleStyle(theme: theme))
                    }

                    BraveNalaRowDivider(theme: theme)

                    BraveNalaRow(title: "開啟電腦的代理伺服器設定", theme: theme) {
                        BraveNalaOutlineButton(title: "開啟代理設定", theme: theme) {
                            _ = viewModel.openSystemProxySettings()
                        }
                    }
                }
            }

            // Card 2: Tab Hibernation & Performance Modes
            BraveNalaCard(theme: theme) {
                VStack(spacing: 0) {
                    BraveNalaRow(
                        title: "記憶體節省模式",
                        subtitle: "釋放閒置背景分頁的記憶體（最長閒置 15 分鐘）",
                        theme: theme
                    ) {
                        Toggle(
                            "",
                            isOn: Binding(
                                get: { viewModel.memorySaverMode },
                                set: { viewModel.setMemorySaverMode($0) }
                            )
                        )
                        .labelsHidden()
                        .toggleStyle(BraveNalaToggleStyle(theme: theme))
                    }

                    BraveNalaRowDivider(theme: theme)

                    BraveNalaRow(
                        title: "省電模式",
                        subtitle: "節流背景分頁計時器與動畫以延長電池續航",
                        theme: theme
                    ) {
                        Toggle(
                            "",
                            isOn: Binding(
                                get: { viewModel.energySaverMode },
                                set: { viewModel.setEnergySaverMode($0) }
                            )
                        )
                        .labelsHidden()
                        .toggleStyle(BraveNalaToggleStyle(theme: theme))
                    }

                    BraveNalaRowDivider(theme: theme)

                    BraveNalaRow(
                        title: "自動休眠閒置分頁",
                        subtitle: "暫停未使用的背景分頁以節省記憶體",
                        theme: theme
                    ) {
                        Toggle(
                            "",
                            isOn: Binding(
                                get: { viewModel.isTabHibernationEnabled },
                                set: { viewModel.setTabHibernationEnabled($0) }
                            )
                        )
                        .labelsHidden()
                        .toggleStyle(BraveNalaToggleStyle(theme: theme))
                    }

                    BraveNalaRowDivider(theme: theme)

                    BraveNalaRow(title: "閒置休眠時間", theme: theme) {
                        HStack(spacing: 10) {
                            Text("\(viewModel.tabHibernationIdleMinutes) 分鐘")
                                .font(.system(size: 13.5, weight: .medium).monospacedDigit())
                                .foregroundStyle(theme.primaryText)
                                .frame(minWidth: 60, alignment: .trailing)

                            Stepper(
                                "",
                                value: Binding(
                                    get: { viewModel.tabHibernationIdleMinutes },
                                    set: { viewModel.setTabHibernationIdleMinutes($0) }
                                ),
                                in: SettingsViewModel.minHibernationIdleMinutes...SettingsViewModel.maxHibernationIdleMinutes
                            )
                            .labelsHidden()
                            .disabled(!viewModel.isTabHibernationEnabled)
                        }
                    }
                }
            }

            // Card 3: Reset Browser Preferences
            BraveNalaCard(theme: theme) {
                VStack(alignment: .leading, spacing: 0) {
                    BraveNalaRow(
                        title: "將設定還原為原始預設值",
                        subtitle: "保留您的書籤、已儲存密碼與金鑰",
                        theme: theme
                    ) {
                        if !isResetConfirmationVisible {
                            BraveNalaOutlineButton(title: "還原設定", tint: .orange, theme: theme) {
                                isResetConfirmationVisible = true
                            }
                        }
                    }

                    if isResetConfirmationVisible {
                        BraveNalaRowDivider(theme: theme)
                        HStack(spacing: 10) {
                            Text("確定要還原所有一般設定嗎？")
                                .font(.system(size: 12.5, weight: .medium))
                                .foregroundStyle(.orange)
                            Spacer()
                            BraveNalaOutlineButton(title: "取消", theme: theme) {
                                isResetConfirmationVisible = false
                            }
                            BraveNalaPrimaryButton(title: "確認還原", theme: theme) {
                                viewModel.resetAllBrowserPreferencesToDefaults()
                                draftProfileName = viewModel.profileDisplayName
                                draftHomeCustomURL = viewModel.homeButtonCustomURL
                                isResetConfirmationVisible = false
                            }
                        }
                        .padding(.horizontal, 20)
                        .padding(.vertical, 12)
                    }
                }
            }
        }
    }

    // MARK: - Section 13: Ora AI (.oraAI)

    @ViewBuilder
    private var oraAISection: some View {
        if let customOraAIView = oraAISettingsContent {
            customOraAIView()
        } else {
            OraAISettingsView(
                configStore: viewModel.oraAIConfigStore,
                mcpManager: .shared,
                isGlobalZeroAIEnabled: viewModel.activePolicy.zeroAiDomainsEnabled,
                isSecurityTestBypassActive: viewModel.isDualZeroAiSecurityTestBypassActive,
                onOpenAIEnginesSettings: {
                    selectTab(.aiEngines)
                },
                onOpenPrivacySecuritySettings: {
                    selectTab(.security)
                },
                onToggleZeroAIProtection: { enabled in
                    await viewModel.setOraAIZeroAIProtectionEnabled(enabled)
                },
                onRestoreAllSecurityDefenses: {
                    viewModel.restoreSafeDefaults()
                }
            )
        }
    }

    // MARK: - Section 14: AI 引擎與金鑰 (.aiEngines)

    private var aiEnginesSection: some View {
        VStack(alignment: .leading, spacing: 16) {
            if let error = viewModel.keyErrorMessage {
                BraveNalaDismissibleAlertBanner(
                    kind: .error,
                    message: error,
                    theme: theme
                ) {
                    viewModel.dismissKeyError()
                }
            }

            BraveNalaCard(theme: theme) {
                VStack(spacing: 0) {
                    ForEach(Array(ProviderKeyDescriptor.allProviders.enumerated()), id: \.element.id) { index, provider in
                        if index > 0 {
                            BraveNalaRowDivider(theme: theme)
                        }
                        providerKeyRow(provider)
                    }
                }
            }

            BraveNalaCard(theme: theme) {
                VStack(alignment: .leading, spacing: 12) {
                    Text("本機 Ollama 端點")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(theme.primaryText)

                    HStack(spacing: 10) {
                        BraveNalaTextField(
                            placeholder: "http://127.0.0.1:11434",
                            text: $viewModel.ollamaEndpoint,
                            theme: theme
                        )

                        BraveNalaPrimaryButton(
                            title: savedOllamaRecently ? "✓ 已儲存" : "儲存",
                            theme: theme
                        ) {
                            if viewModel.saveOllamaEndpoint(viewModel.ollamaEndpoint) {
                                triggerBriefFlag { savedOllamaRecently = $0 }
                            }
                        }
                    }
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 16)
            }
        }
    }

    private func providerKeyRow(_ provider: ProviderKeyDescriptor) -> some View {
        let configured = viewModel.isSecretConfigured(provider.identifier)
        let draftTrimmed = (viewModel.draftInputs[provider.identifier] ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 10) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(provider.title)
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(theme.primaryText)
                    Text(provider.subtitle)
                        .font(.system(size: 12.5))
                        .foregroundStyle(theme.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Spacer(minLength: 8)

                Text(configured ? "已設定" : "未設定")
                    .font(.system(size: 11.5, weight: .semibold))
                    .padding(.horizontal, 9)
                    .padding(.vertical, 3)
                    .background(configured ? Color.green.opacity(0.16) : theme.secondaryText.opacity(0.14))
                    .foregroundStyle(configured ? Color(red: 0.30, green: 0.82, blue: 0.48) : theme.secondaryText)
                    .clipShape(Capsule())
            }

            HStack(spacing: 8) {
                BraveNalaSecureField(
                    placeholder: provider.placeholder,
                    text: Binding(
                        get: { viewModel.draftInputs[provider.identifier] ?? "" },
                        set: { viewModel.draftInputs[provider.identifier] = $0 }
                    ),
                    theme: theme
                )

                BraveNalaOutlineButton(
                    title: "儲存",
                    isDisabled: draftTrimmed.isEmpty,
                    theme: theme
                ) {
                    _ = viewModel.saveDraftSecret(for: provider.identifier)
                }

                if configured {
                    BraveNalaOutlineButton(
                        title: "清除",
                        tint: .red,
                        theme: theme
                    ) {
                        _ = viewModel.clearSecret(for: provider.identifier)
                    }
                }
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
    }

    // MARK: - Section 15: 本機 MCP (.localMcp)

    private var localMcpSection: some View {
        VStack(alignment: .leading, spacing: 16) {
            if let error = viewModel.mcpErrorMessage {
                BraveNalaDismissibleAlertBanner(
                    kind: .error,
                    message: error,
                    theme: theme
                ) {
                    viewModel.dismissMcpError()
                }
            }

            BraveNalaCard(theme: theme) {
                VStack(spacing: 0) {
                    HStack(spacing: 12) {
                        Circle()
                            .fill(viewModel.isMcpServerRunning ? Color.green : theme.secondaryText.opacity(0.45))
                            .frame(width: 10, height: 10)

                        VStack(alignment: .leading, spacing: 3) {
                            Text(viewModel.isMcpServerRunning ? "運行中" : "已停止")
                                .font(.system(size: 14, weight: .medium))
                                .foregroundStyle(theme.primaryText)
                            Text("僅監聽本機 127.0.0.1")
                                .font(.system(size: 12.5))
                                .foregroundStyle(theme.secondaryText)
                        }

                        Spacer(minLength: 8)

                        if !viewModel.isMcpServerRunning {
                            HStack(spacing: 6) {
                                Text("埠號")
                                    .font(.system(size: 12.5))
                                    .foregroundStyle(theme.secondaryText)
                                BraveNalaTextField(
                                    placeholder: "0",
                                    text: $viewModel.mcpPortInput,
                                    theme: theme
                                )
                                .frame(width: 68)
                            }
                        }

                        if viewModel.isMcpServerRunning {
                            BraveNalaOutlineButton(
                                title: "停止",
                                tint: .red,
                                isDisabled: viewModel.isMcpServerBusy,
                                theme: theme
                            ) {
                                Task {
                                    await viewModel.toggleLocalMcpServer()
                                }
                            }
                        } else {
                            BraveNalaPrimaryButton(
                                title: viewModel.isMcpServerBusy ? "啟動中…" : "啟動",
                                isDisabled: viewModel.isMcpServerBusy,
                                theme: theme
                            ) {
                                Task {
                                    await viewModel.toggleLocalMcpServer()
                                }
                            }
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.vertical, 15)

                    if let boundAddr = viewModel.mcpBoundAddress {
                        BraveNalaRowDivider(theme: theme)
                        BraveNalaRow(title: "端點位址", theme: theme) {
                            Text("http://\(boundAddr)/mcp")
                                .font(.system(size: 12.5).monospaced())
                                .foregroundStyle(theme.accentPeriwinkle)
                                .textSelection(.enabled)
                        }
                    }

                    if let tokenPath = viewModel.mcpTokenFilePath {
                        BraveNalaRowDivider(theme: theme)
                        BraveNalaRow(title: "Token 檔案", theme: theme) {
                            Text(tokenPath)
                                .font(.system(size: 12).monospaced())
                                .foregroundStyle(theme.secondaryText)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .frame(maxWidth: 300, alignment: .trailing)
                                .textSelection(.enabled)
                        }
                    }

                    BraveNalaRowDivider(theme: theme)

                    BraveNalaRow(
                        title: "Authenticated Session Bridge",
                        subtitle: "僅監聽 127.0.0.1（0600 隨機 Token），轉發至已登入活體分頁且零觸碰帳密與 Cookie",
                        theme: theme
                    ) {
                        HStack(spacing: 8) {
                            Circle()
                                .fill(viewModel.isSessionBridgeRunning ? Color.green : theme.secondaryText.opacity(0.4))
                                .frame(width: 8, height: 8)
                            if let bridgeAddr = viewModel.sessionBridgeAddress, viewModel.isSessionBridgeRunning {
                                Text(bridgeAddr)
                                    .font(.system(size: 12).monospaced())
                                    .foregroundStyle(theme.accentPeriwinkle)
                                    .textSelection(.enabled)
                            } else {
                                Text("未啟動")
                                    .font(.system(size: 12))
                                    .foregroundStyle(theme.secondaryText)
                            }
                        }
                    }
                }
            }

            BraveNalaCard(theme: theme) {
                VStack(alignment: .leading, spacing: 0) {
                    HStack(spacing: 12) {
                        Circle()
                            .fill(viewModel.isRemoteMcpTunnelRunning ? Color.green : theme.secondaryText.opacity(0.45))
                            .frame(width: 10, height: 10)

                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 8) {
                                Text("遠端 HTTPS 隧道（固定網域）")
                                    .font(.system(size: 14, weight: .medium))
                                    .foregroundStyle(theme.primaryText)

                                if viewModel.isRemoteMcpTunnelRunning {
                                    Text("固定網域連線中 · \(viewModel.activeRemoteClientCount) 連線")
                                        .font(.system(size: 11, weight: .semibold))
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 2)
                                        .background(Color.green.opacity(0.16), in: Capsule())
                                        .foregroundStyle(Color(red: 0.30, green: 0.82, blue: 0.48))
                                }
                            }

                            Text(
                                viewModel.isRemoteMcpTunnelRunning
                                    ? "固定網域連線中；重開 Prism 自動恢復且保留 OAuth 授權"
                                    : (viewModel.remoteMcpFixedMode == .officialFreeRelay
                                        ? "免費領取本機永久專屬 HTTPS 固定網址，免買網域、免裝額外工具"
                                        : "綁定個人 Cloudflare 固定網域，重開自動連線且免重新授權")
                            )
                            .font(.system(size: 12))
                            .foregroundStyle(theme.secondaryText)
                        }

                        Spacer(minLength: 8)

                        if viewModel.isRemoteMcpTunnelRunning {
                            Button {
                                Task { await viewModel.triggerRemoteMcpKillSwitch() }
                            } label: {
                                HStack(spacing: 6) {
                                    Image(systemName: "xmark.octagon.fill")
                                        .font(.system(size: 12, weight: .semibold))
                                    Text(viewModel.isRemoteMcpTunnelBusy ? "中斷中…" : "一鍵斷開（Kill Switch）")
                                        .font(typographyScale.font(size: 13, weight: .semibold))
                                        .lineLimit(1)
                                }
                                .foregroundStyle(.white)
                                .padding(.horizontal, 16)
                                .frame(minHeight: max(34, typographyScale.scaled(34)))
                                .background(Capsule().fill(Color.red))
                                .opacity(viewModel.isRemoteMcpTunnelBusy ? 0.55 : 1.0)
                                .contentShape(Capsule())
                            }
                            .buttonStyle(.plain)
                            .disabled(viewModel.isRemoteMcpTunnelBusy)
                        } else {
                            BraveNalaPrimaryButton(
                                title: viewModel.isRemoteMcpTunnelBusy ? "連線中…" : "啟動固定連線",
                                isDisabled: viewModel.isRemoteMcpTunnelBusy,
                                theme: theme
                            ) {
                                Task { await viewModel.toggleRemoteMcpTunnel() }
                            }
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.vertical, 15)

                    BraveNalaRowDivider(theme: theme)

                    BraveNalaRow(title: "固定網域來源", theme: theme) {
                        BraveNalaSelectDropdown(
                            options: RemoteMcpFixedDomainMode.allCases.map {
                                BraveDropdownOption(value: $0, title: $0.displayName)
                            },
                            selection: viewModel.remoteMcpFixedMode,
                            theme: theme
                        ) { mode in
                            viewModel.setRemoteMcpFixedMode(mode)
                        }
                        .disabled(viewModel.isRemoteMcpTunnelRunning || viewModel.isRemoteMcpTunnelBusy)
                        .opacity(viewModel.isRemoteMcpTunnelRunning ? 0.65 : 1.0)
                    }

                    if viewModel.remoteMcpFixedMode == .customCloudflareDomain {
                        BraveNalaRowDivider(theme: theme)

                        BraveNalaRow(
                            title: "固定公開網域",
                            subtitle: "於 Cloudflare Zero Trust 綁定的自訂網域（例如 mcp.yourdomain.com）",
                            theme: theme
                        ) {
                            HStack(spacing: 8) {
                                BraveNalaTextField(
                                    placeholder: "mcp.yourdomain.com",
                                    text: $viewModel.remoteMcpFixedHostnameInput,
                                    theme: theme
                                )
                                .frame(width: 220)
                                .disabled(viewModel.isRemoteMcpTunnelRunning || viewModel.isRemoteMcpTunnelBusy)
                                if !viewModel.isRemoteMcpTunnelRunning {
                                    BraveNalaOutlineButton(title: "儲存", theme: theme) {
                                        _ = viewModel.saveRemoteMcpFixedDomainSettings()
                                    }
                                }
                            }
                        }

                        BraveNalaRowDivider(theme: theme)

                        BraveNalaRow(
                            title: "固定本機監聽埠號",
                            subtitle: "Cloudflare Public Hostname 請指向 http://127.0.0.1:\(viewModel.remoteMcpFixedPortInput.isEmpty ? "49200" : viewModel.remoteMcpFixedPortInput)",
                            theme: theme
                        ) {
                            BraveNalaTextField(
                                placeholder: "49200",
                                text: $viewModel.remoteMcpFixedPortInput,
                                theme: theme
                            )
                            .frame(width: 96)
                            .disabled(viewModel.isRemoteMcpTunnelRunning || viewModel.isRemoteMcpTunnelBusy)
                        }

                        BraveNalaRowDivider(theme: theme)

                        BraveNalaRow(
                            title: "Cloudflare Tunnel Token",
                            subtitle: viewModel.isCloudflareTunnelTokenConfigured
                                ? "已安全儲存於 macOS 鑰匙圈（啟動時透過環境變數傳遞，不留明文）"
                                : "貼上 Cloudflare Zero Trust 建立 Named Tunnel 取得之 Token（僅存鑰匙圈）",
                            theme: theme
                        ) {
                            HStack(spacing: 8) {
                                BraveNalaSecureField(
                                    placeholder: viewModel.isCloudflareTunnelTokenConfigured ? "已設定（輸入以更新）" : "貼上 Tunnel Token",
                                    text: $viewModel.remoteMcpTunnelTokenDraft,
                                    theme: theme
                                )
                                .frame(width: 210)
                                .disabled(viewModel.isRemoteMcpTunnelRunning || viewModel.isRemoteMcpTunnelBusy)

                                BraveNalaOutlineButton(title: "儲存", theme: theme) {
                                    _ = viewModel.saveCloudflareNamedTunnelToken()
                                }
                                .disabled(viewModel.isRemoteMcpTunnelRunning || viewModel.isRemoteMcpTunnelBusy)

                                if viewModel.isCloudflareTunnelTokenConfigured && !viewModel.isRemoteMcpTunnelRunning {
                                    BraveNalaOutlineButton(title: "清除", tint: .red, theme: theme) {
                                        _ = viewModel.clearCloudflareNamedTunnelToken()
                                    }
                                }
                            }
                        }
                    }

                    BraveNalaRowDivider(theme: theme)

                    BraveNalaRow(
                        title: "啟動 Prism 時自動連線（免重連）",
                        subtitle: "重開瀏覽器後自動恢復固定網域隧道與 OAuth 授權，僅在按 Kill Switch 時撤銷",
                        theme: theme
                    ) {
                        Toggle(
                            "",
                            isOn: Binding(
                                get: { viewModel.remoteMcpAutoStartOnLaunch },
                                set: { viewModel.setRemoteMcpAutoStartOnLaunch($0) }
                            )
                        )
                        .labelsHidden()
                        .toggleStyle(BraveNalaToggleStyle(theme: theme))
                    }

                    if let remoteError = viewModel.remoteMcpErrorMessage {
                        BraveNalaRowDivider(theme: theme)
                        Text(remoteError)
                            .font(.system(size: 12))
                            .foregroundStyle(Color.red)
                            .padding(.horizontal, 20)
                            .padding(.vertical, 10)
                    }

                    if let publicEndpoint = viewModel.effectiveRemoteMcpFixedEndpoint {
                        BraveNalaRowDivider(theme: theme)
                        BraveNalaRow(title: "固定 HTTPS 端點", theme: theme) {
                            HStack(spacing: 8) {
                                Text(publicEndpoint)
                                    .font(.system(size: 12).monospaced())
                                    .foregroundStyle(theme.accentPeriwinkle)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                    .textSelection(.enabled)
                                BraveNalaOutlineButton(
                                    title: copiedRemoteMcpUrlRecently ? "✓ 已複製" : "複製網址",
                                    theme: theme
                                ) {
                                    if viewModel.copyRemoteMcpEndpointToPasteboard() {
                                        triggerBriefFlag { copiedRemoteMcpUrlRecently = $0 }
                                    }
                                }
                            }
                        }
                    }
                }
            }

            BraveNalaCard(theme: theme) {
                VStack(alignment: .leading, spacing: 0) {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("已發佈 Zero-Code Web-to-MCP 自訂工具")
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(theme.primaryText)
                            Text("透過工具列操作錄製發佈的自動化流程，由 prism-dsl 靜態驗證後暴露給外部 MCP 客戶端")
                                .font(.system(size: 12))
                                .foregroundStyle(theme.secondaryText)
                        }
                        Spacer()
                        BraveNalaOutlineButton(title: "重新整理", theme: theme) {
                            viewModel.refreshCustomMcpTools()
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.vertical, 14)

                    if viewModel.customMcpTools.isEmpty {
                        BraveNalaRowDivider(theme: theme)
                        Text("尚未發佈任何自訂工具。可點擊工具列的「操作錄製」按鈕錄製流程並一鍵發佈。")
                            .font(.system(size: 12.5))
                            .foregroundStyle(theme.secondaryText)
                            .padding(.horizontal, 20)
                            .padding(.vertical, 14)
                    } else {
                        ForEach(viewModel.customMcpTools) { tool in
                            BraveNalaRowDivider(theme: theme)
                            HStack(alignment: .center, spacing: 12) {
                                VStack(alignment: .leading, spacing: 3) {
                                    HStack(spacing: 8) {
                                        Text(tool.name)
                                            .font(.system(size: 13, weight: .semibold, design: .monospaced))
                                            .foregroundStyle(theme.primaryText)
                                        Text("\(tool.parameters.count) 參數")
                                            .font(.system(size: 11))
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 2)
                                            .background(theme.accentPeriwinkle.opacity(0.14), in: Capsule())
                                            .foregroundStyle(theme.accentPeriwinkle)
                                    }
                                    if !tool.description.isEmpty {
                                        Text(tool.description)
                                            .font(.system(size: 12))
                                            .foregroundStyle(theme.secondaryText)
                                            .lineLimit(2)
                                    }
                                    if !tool.allowedOrigins.isEmpty {
                                        Text("來源：\(tool.allowedOrigins.joined(separator: ", "))")
                                            .font(.system(size: 11, design: .monospaced))
                                            .foregroundStyle(theme.secondaryText)
                                            .lineLimit(1)
                                    }
                                }
                                Spacer(minLength: 8)
                                BraveNalaOutlineButton(title: "刪除", tint: .red, theme: theme) {
                                    _ = viewModel.removeCustomMcpTool(named: tool.name)
                                }
                            }
                            .padding(.horizontal, 20)
                            .padding(.vertical, 12)
                        }
                    }
                }
            }

            BraveNalaCard(theme: theme) {
                VStack(alignment: .leading, spacing: 0) {
                    BraveNalaRow(title: "AI 客戶端", theme: theme) {
                        BraveNalaSelectDropdown(
                            options: McpClientKind.allCases.map {
                                BraveDropdownOption(value: $0, title: $0.displayName)
                            },
                            selection: viewModel.mcpSelectedClient,
                            theme: theme
                        ) { client in
                            viewModel.mcpSelectedClient = client
                        }
                    }

                    BraveNalaRowDivider(theme: theme)

                    BraveNalaRow(title: "連線模式", theme: theme) {
                        BraveNalaSelectDropdown(
                            options: McpTransportMode.allCases.map {
                                BraveDropdownOption(value: $0, title: $0.displayName)
                            },
                            selection: viewModel.mcpSelectedTransport,
                            theme: theme
                        ) { mode in
                            viewModel.mcpSelectedTransport = mode
                        }
                    }

                    if viewModel.mcpSelectedTransport == .stdio || viewModel.mcpSelectedClient == .chatGPT {
                        BraveNalaRowDivider(theme: theme)
                        BraveNalaRow(
                            title: "使用 prism-mcp-stdio 零參數直連",
                            subtitle: "免帶參數與 Token，自動對接本機 127.0.0.1 伺服器",
                            theme: theme
                        ) {
                            Toggle("", isOn: $viewModel.mcpUseStandaloneStdioBinary)
                                .labelsHidden()
                                .toggleStyle(BraveNalaToggleStyle(theme: theme))
                        }
                    }

                    let guidance = viewModel.mcpSelectedClient.platformGuidance
                    BraveNalaRowDivider(theme: theme)
                    VStack(alignment: .leading, spacing: 4) {
                        Text("支援介面：\(guidance.supportedSurfaces.joined(separator: " · "))")
                            .font(.system(size: 12))
                            .foregroundStyle(theme.secondaryText)
                        if let remotePath = guidance.remoteRegistrationPath,
                           viewModel.mcpSelectedTransport == .remoteHttpsOAuth
                        {
                            Text("註冊位置：\(remotePath)")
                                .font(.system(size: 12))
                                .foregroundStyle(theme.secondaryText)
                        }
                        if let mobileNote = guidance.mobileAutoSyncNote {
                            Text(mobileNote)
                                .font(.system(size: 12))
                                .foregroundStyle(theme.secondaryText)
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.vertical, 10)

                    if let generated = viewModel.mcpGeneratedConfig {
                        BraveNalaRowDivider(theme: theme)

                        VStack(alignment: .leading, spacing: 10) {
                            HStack(spacing: 10) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(generated.targetConfigPath)
                                        .font(.system(size: 12).monospaced())
                                        .foregroundStyle(theme.secondaryText)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                    if !generated.secondaryConfigPaths.isEmpty {
                                        Text("亦支援：\(generated.secondaryConfigPaths.joined(separator: "、"))")
                                            .font(.system(size: 11.5))
                                            .foregroundStyle(theme.secondaryText)
                                            .lineLimit(1)
                                            .truncationMode(.middle)
                                    }
                                }
                                Spacer()
                                if viewModel.mcpSelectedClient.supportsDirectLocalJsonInstall {
                                    BraveNalaPrimaryButton(
                                        title: installedMcpConfigRecently ? "✓ 已寫入" : "寫入設定檔",
                                        theme: theme
                                    ) {
                                        if viewModel.installMcpConfigForSelectedClient() {
                                            triggerBriefFlag { installedMcpConfigRecently = $0 }
                                        }
                                    }
                                }
                                BraveNalaOutlineButton(
                                    title: copiedMcpConfigRecently ? "✓ 已複製" : "複製設定",
                                    theme: theme
                                ) {
                                    if viewModel.copyGeneratedMcpConfigToPasteboard() {
                                        triggerBriefFlag { copiedMcpConfigRecently = $0 }
                                    }
                                }
                            }

                            ScrollView(.horizontal, showsIndicators: false) {
                                Text(generated.jsonSnippet)
                                    .font(.system(size: 12, design: .monospaced))
                                    .foregroundStyle(theme.primaryText)
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(12)
                            }
                            .background(theme.searchFieldBackground)
                            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .stroke(theme.cardBorder, lineWidth: 1)
                            )

                            if let instruction = generated.tokenSetupInstruction {
                                Text(instruction)
                                    .font(.system(size: 12).monospaced())
                                    .foregroundStyle(theme.secondaryText)
                                    .textSelection(.enabled)
                            }
                        }
                        .padding(.horizontal, 20)
                        .padding(.vertical, 14)
                    } else if viewModel.mcpSelectedTransport == .remoteHttpsOAuth {
                        BraveNalaRowDivider(theme: theme)
                        Text("請先於上方啟動「遠端 HTTPS 隧道」，系統將自動產生公開 HTTPS 端點與對應設定。")
                            .font(.system(size: 12.5))
                            .foregroundStyle(theme.secondaryText)
                            .padding(.horizontal, 20)
                            .padding(.vertical, 14)
                    }

                    if viewModel.mcpSelectedClient == .chatGPT, let codexConfig = viewModel.mcpCodexTomlConfig {
                        BraveNalaRowDivider(theme: theme)

                        VStack(alignment: .leading, spacing: 10) {
                            HStack(spacing: 10) {
                                Text("ChatGPT Codex（\(codexConfig.targetConfigPath)）")
                                    .font(.system(size: 12.5, weight: .medium))
                                    .foregroundStyle(theme.primaryText)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Spacer()
                                BraveNalaOutlineButton(
                                    title: copiedCodexTomlRecently ? "✓ 已複製" : "複製 TOML",
                                    theme: theme
                                ) {
                                    if viewModel.copyCodexTomlConfigToPasteboard() {
                                        triggerBriefFlag { copiedCodexTomlRecently = $0 }
                                    }
                                }
                            }

                            ScrollView(.horizontal, showsIndicators: false) {
                                Text(codexConfig.tomlSnippet)
                                    .font(.system(size: 12, design: .monospaced))
                                    .foregroundStyle(theme.primaryText)
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(12)
                            }
                            .background(theme.searchFieldBackground)
                            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .stroke(theme.cardBorder, lineWidth: 1)
                            )
                        }
                        .padding(.horizontal, 20)
                        .padding(.vertical, 14)
                    }
                }
            }
        }
    }
}

// MARK: - Brave Nala Design System Palette (Dark + Light)

private struct BraveNalaTheme {
    let colorScheme: ColorScheme

    var isDark: Bool { colorScheme == .dark }

    var outerBackground: Color {
        isDark ? Color(hex: 0x17181C) : Color(hex: 0xF8F9FA)
    }

    var contentCanvasBackground: Color {
        isDark ? Color(hex: 0x111215) : Color(hex: 0xF1F3F5)
    }

    var cardBackground: Color {
        isDark ? Color(hex: 0x1C1D22) : Color(hex: 0xFFFFFF)
    }

    var cardBorder: Color {
        isDark ? Color.white.opacity(0.07) : Color.black.opacity(0.08)
    }

    var rowDivider: Color {
        isDark ? Color.white.opacity(0.07) : Color.black.opacity(0.07)
    }

    var sidebarDivider: Color {
        isDark ? Color.white.opacity(0.09) : Color.black.opacity(0.08)
    }

    var accentPeriwinkle: Color {
        isDark ? Color(hex: 0x95A2FF) : Color(hex: 0x4C54D2)
    }

    var searchFocusCoral: Color {
        Color(hex: 0xF08A7B)
    }

    var searchFieldBackground: Color {
        isDark ? Color(hex: 0x131418) : Color(hex: 0xFFFFFF)
    }

    var searchFieldBorder: Color {
        isDark ? Color.white.opacity(0.14) : Color.black.opacity(0.15)
    }

    var dropdownBackground: Color {
        isDark ? Color(hex: 0x1B1C20) : Color(hex: 0xFFFFFF)
    }

    var dropdownBorder: Color {
        isDark ? Color.white.opacity(0.16) : Color.black.opacity(0.16)
    }

    var outlineButtonBorder: Color {
        isDark ? Color.white.opacity(0.24) : Color.black.opacity(0.22)
    }

    var toggleOffTrack: Color {
        isDark ? Color(hex: 0x3E414C) : Color(hex: 0xCED4DA)
    }

    var toggleOnKnob: Color {
        isDark ? Color(hex: 0x1C1D22) : Color(hex: 0xFFFFFF)
    }

    var primaryText: Color {
        isDark ? Color.white.opacity(0.92) : Color(hex: 0x1C1E26)
    }

    var secondaryText: Color {
        isDark ? Color.white.opacity(0.60) : Color(hex: 0x5E6472)
    }

    var sidebarHoverBackground: Color {
        isDark ? Color.white.opacity(0.04) : Color.black.opacity(0.04)
    }
}

// MARK: - Native AppKit NSMenu Dropdown Engine (Zero SwiftUI Menu Hit-Test Glitches)

private struct BraveDropdownOption<Value: Hashable>: Identifiable {
    let value: Value
    let title: String

    var id: Value { value }
}

private struct NativeMenuEntry {
    let title: String
    let isSelected: Bool
    let action: @MainActor () -> Void
}

@MainActor
private final class NativeMenuActionTarget: NSObject {
    private let handler: @MainActor () -> Void

    init(handler: @escaping @MainActor () -> Void) {
        self.handler = handler
        super.init()
    }

    @objc func invoke(_ sender: NSMenuItem) {
        handler()
    }
}

private final class FlippedMenuAnchorNSView: NSView {
    override var isFlipped: Bool { true }
}

@MainActor
private final class NativeMenuPresenter: ObservableObject {
    weak var anchorView: NSView?

    func popUp(entries: [NativeMenuEntry], minimumWidth: CGFloat = 180) {
        guard let anchorView else { return }

        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.minimumWidth = max(anchorView.bounds.width, minimumWidth)

        // Retain targets synchronously for the entire duration of `menu.popUp(...)`.
        var targets: [NativeMenuActionTarget] = []
        targets.reserveCapacity(entries.count)

        for entry in entries {
            let target = NativeMenuActionTarget(handler: entry.action)
            targets.append(target)
            let item = NSMenuItem(
                title: entry.title,
                action: #selector(NativeMenuActionTarget.invoke(_:)),
                keyEquivalent: ""
            )
            item.target = target
            item.state = entry.isSelected ? .on : .off
            item.isEnabled = true
            menu.addItem(item)
        }

        let origin = NSPoint(x: 0, y: anchorView.bounds.height + 4)
        menu.popUp(positioning: nil, at: origin, in: anchorView)
        _ = targets.count
    }
}

private struct NativeMenuAnchorRepresentable: NSViewRepresentable {
    let presenter: NativeMenuPresenter

    func makeNSView(context: Context) -> NSView {
        let view = FlippedMenuAnchorNSView(frame: .zero)
        presenter.anchorView = view
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        presenter.anchorView = nsView
    }
}

/// Custom 210x34pt rounded dropdown backed by a native AppKit `NSMenu` for 100% reliable first-click
/// presentation, active checkmark highlighting, and keyboard navigation inside `NSHostingView`.
private struct BraveNalaSelectDropdown<Value: Hashable>: View {
    let options: [BraveDropdownOption<Value>]
    let selection: Value
    let theme: BraveNalaTheme
    let onSelect: @MainActor (Value) -> Void

    @StateObject private var presenter = NativeMenuPresenter()
    @Environment(\.prismTypographyMetrics) private var typography
    @State private var isHovered = false

    private var selectionTitle: String {
        options.first(where: { $0.value == selection })?.title ?? ""
    }

    var body: some View {
        Button {
            let entries = options.map { option in
                NativeMenuEntry(
                    title: option.title,
                    isSelected: option.value == selection
                ) {
                    onSelect(option.value)
                }
            }
            presenter.popUp(entries: entries, minimumWidth: 210)
        } label: {
            HStack(spacing: 8) {
                Text(selectionTitle)
                    .font(typography.font(size: 13))
                    .foregroundStyle(theme.primaryText)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                Spacer(minLength: 4)
                Image(systemName: "chevron.down")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(theme.secondaryText)
            }
            .padding(.horizontal, 12)
            .frame(width: 210, height: max(34, typography.scaled(34)))
            .background(theme.dropdownBackground)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .stroke(isHovered ? theme.outlineButtonBorder : theme.dropdownBorder, lineWidth: 1)
            )
            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
        .background(NativeMenuAnchorRepresentable(presenter: presenter))
        .accessibilityLabel(selectionTitle)
        .onHover { hovering in
            isHovered = hovering
        }
    }
}

/// Pill outline button backed by native `NSMenu` (e.g. `新增語言`).
private struct BraveNalaOutlineMenuButton: View {
    let title: String
    let entries: [NativeMenuEntry]
    let theme: BraveNalaTheme

    @StateObject private var presenter = NativeMenuPresenter()
    @Environment(\.prismTypographyMetrics) private var typography
    @State private var isHovered = false

    var body: some View {
        Button {
            presenter.popUp(entries: entries, minimumWidth: 200)
        } label: {
            HStack(spacing: 6) {
                Text(title)
                    .font(typography.font(size: 13, weight: .medium))
                    .foregroundStyle(theme.primaryText)
                    .lineLimit(1)
                Image(systemName: "chevron.down")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(theme.secondaryText)
            }
            .padding(.horizontal, 16)
            .frame(minHeight: max(34, typography.scaled(34)))
            .background(
                Capsule()
                    .fill(isHovered ? theme.sidebarHoverBackground : Color.clear)
            )
            .overlay(
                Capsule()
                    .stroke(theme.outlineButtonBorder, lineWidth: 1)
            )
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .background(NativeMenuAnchorRepresentable(presenter: presenter))
        .fixedSize()
        .accessibilityLabel(title)
        .onHover { hovering in
            isHovered = hovering
        }
    }
}

// MARK: - Brave Nala Custom Controls (Native Components)

private struct BraveBrandShieldIcon: View {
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

private struct BraveNalaSidebarRow: View {
    let tab: SettingsTab
    let isSelected: Bool
    let showRelaxedBadge: Bool
    let theme: BraveNalaTheme
    let action: () -> Void

    @Environment(\.prismTypographyMetrics) private var typography
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 0) {
                UnevenRoundedRectangle(
                    topLeadingRadius: 0,
                    bottomLeadingRadius: 0,
                    bottomTrailingRadius: 2.5,
                    topTrailingRadius: 2.5,
                    style: .continuous
                )
                .fill(isSelected ? theme.accentPeriwinkle : Color.clear)
                .frame(width: 3.5, height: 24)

                HStack(spacing: 14) {
                    Image(systemName: tab.symbolName)
                        .font(.system(size: 14.5, weight: isSelected ? .semibold : .regular))
                        .foregroundStyle(isSelected ? theme.accentPeriwinkle : theme.primaryText.opacity(0.86))
                        .frame(width: 20, alignment: .center)

                    Text(tab.title)
                        .font(typography.font(size: 14, weight: isSelected ? .semibold : .regular))
                        .foregroundStyle(isSelected ? theme.accentPeriwinkle : theme.primaryText.opacity(0.88))
                        .lineLimit(1)

                    Spacer(minLength: 4)

                    if showRelaxedBadge {
                        HStack(spacing: 4) {
                            Circle()
                                .fill(Color.orange)
                                .frame(width: 6, height: 6)
                            Text("RELAXED")
                                .font(.system(size: 9.5, weight: .bold))
                                .foregroundStyle(.orange)
                        }
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.orange.opacity(0.16))
                        .clipShape(Capsule())
                    }
                }
                .padding(.leading, 18.5)
                .padding(.trailing, 14)
            }
            .frame(minHeight: max(38, typography.scaled(38)))
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(isHovered && !isSelected ? theme.sidebarHoverBackground : Color.clear)
                    .padding(.horizontal, 8)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            isHovered = hovering
        }
    }
}

private struct BraveNalaCard<Content: View>: View {
    let theme: BraveNalaTheme
    @ViewBuilder let content: () -> Content

    var body: some View {
        content()
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(theme.cardBackground)
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .stroke(theme.cardBorder, lineWidth: 1)
            )
    }
}

private struct BraveNalaRow<Control: View>: View {
    let title: String
    let subtitle: String?
    let theme: BraveNalaTheme
    @ViewBuilder let control: () -> Control
    @Environment(\.prismTypographyMetrics) private var typography

    init(
        title: String,
        subtitle: String? = nil,
        theme: BraveNalaTheme,
        @ViewBuilder control: @escaping () -> Control
    ) {
        self.title = title
        self.subtitle = subtitle
        self.theme = theme
        self.control = control
    }

    var body: some View {
        HStack(alignment: .center, spacing: 16) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(typography.font(size: 14, weight: .regular))
                    .foregroundStyle(theme.primaryText)
                    .fixedSize(horizontal: false, vertical: true)

                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(typography.font(size: 12.5))
                        .foregroundStyle(theme.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            Spacer(minLength: 12)

            control()
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
    }
}

private struct BraveNalaRowDivider: View {
    let theme: BraveNalaTheme

    var body: some View {
        Rectangle()
            .fill(theme.rowDivider)
            .frame(height: 1)
    }
}

/// Custom 42x24pt toggle matching Brave Nala styling.
private struct BraveNalaToggleStyle: ToggleStyle {
    let theme: BraveNalaTheme
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        Button {
            withAnimation(.easeInOut(duration: 0.16)) {
                configuration.isOn.toggle()
            }
        } label: {
            ZStack(alignment: configuration.isOn ? .trailing : .leading) {
                Capsule()
                    .fill(configuration.isOn ? theme.accentPeriwinkle : theme.toggleOffTrack)
                    .frame(width: 42, height: 24)

                Circle()
                    .fill(configuration.isOn ? theme.toggleOnKnob : Color.white)
                    .frame(width: 18, height: 18)
                    .padding(3)
            }
            .opacity(isEnabled ? 1.0 : 0.45)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }
}

/// Pill outline button.
private struct BraveNalaOutlineButton: View {
    let title: String
    var tint: Color? = nil
    var isDisabled: Bool = false
    let theme: BraveNalaTheme
    let action: () -> Void

    @Environment(\.prismTypographyMetrics) private var typography
    @State private var isHovered = false

    var body: some View {
        let strokeColor = tint?.opacity(0.55) ?? theme.outlineButtonBorder
        let labelColor = tint ?? theme.primaryText

        Button(action: action) {
            Text(title)
                .font(typography.font(size: 13, weight: .medium))
                .foregroundStyle(labelColor)
                .lineLimit(1)
                .padding(.horizontal, 18)
                .frame(minHeight: max(34, typography.scaled(34)))
                .background(
                    Capsule()
                        .fill(isHovered ? theme.sidebarHoverBackground : Color.clear)
                )
                .overlay(
                    Capsule()
                        .stroke(strokeColor, lineWidth: 1)
                )
                .opacity(isDisabled ? 0.45 : 1.0)
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
        .onHover { hovering in
            isHovered = hovering
        }
    }
}

/// Filled primary pill button.
private struct BraveNalaPrimaryButton: View {
    let title: String
    var isDisabled: Bool = false
    let theme: BraveNalaTheme
    let action: () -> Void

    @Environment(\.prismTypographyMetrics) private var typography

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(typography.font(size: 13, weight: .semibold))
                .foregroundStyle(theme.isDark ? Color(hex: 0x14151A) : Color.white)
                .lineLimit(1)
                .padding(.horizontal, 18)
                .frame(minHeight: max(34, typography.scaled(34)))
                .background(Capsule().fill(theme.accentPeriwinkle))
                .opacity(isDisabled ? 0.45 : 1.0)
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
    }
}

private struct BraveNalaTextField: View {
    let placeholder: String
    @Binding var text: String
    let theme: BraveNalaTheme
    @Environment(\.prismTypographyMetrics) private var typography

    var body: some View {
        TextField(placeholder, text: $text)
            .textFieldStyle(.plain)
            .font(typography.font(size: 13))
            .foregroundStyle(theme.primaryText)
            .padding(.horizontal, 11)
            .frame(height: max(34, typography.scaled(34)))
            .background(theme.searchFieldBackground)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .stroke(theme.dropdownBorder, lineWidth: 1)
            )
    }
}

private struct BraveNalaIMETextField: View {
    let placeholder: String
    @Binding var text: String
    let theme: BraveNalaTheme
    var onSubmit: (@MainActor () -> Void)? = nil
    @Environment(\.prismTypographyMetrics) private var typography

    var body: some View {
        NativeIMETextField(
            placeholder,
            text: $text,
            fontSize: typography.scaled(13),
            onSubmit: onSubmit
        )
        .padding(.horizontal, 10)
        .frame(height: max(34, typography.scaled(34)))
        .background(theme.searchFieldBackground)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .stroke(theme.dropdownBorder, lineWidth: 1)
        )
    }
}

/// Isolated observer view rendering live MB download & extraction progress for
/// `ChromeExtensionManager.installState` without triggering full-page Settings redraws.
@MainActor
private struct ChromeExtensionInstallProgressView: View {
    @ObservedObject var manager: ChromeExtensionManager
    let theme: BraveNalaTheme

    var body: some View {
        switch manager.installState {
        case .downloading(_, let receivedBytes, let expectedBytes):
            let receivedMB = Double(max(0, receivedBytes)) / 1_048_576.0
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    if expectedBytes > 0 {
                        let clampedReceived = min(Double(max(0, receivedBytes)), Double(expectedBytes))
                        let expectedMB = Double(expectedBytes) / 1_048_576.0
                        let percent = Int((clampedReceived / Double(expectedBytes) * 100.0).rounded())
                        ProgressView(value: clampedReceived, total: Double(expectedBytes))
                            .progressViewStyle(.linear)
                            .tint(theme.accentPeriwinkle)
                        Text(String(format: "%.1f / %.1f MB (%d%%)", receivedMB, expectedMB, percent))
                            .font(.system(size: 11.5).monospacedDigit())
                            .foregroundStyle(theme.secondaryText)
                            .fixedSize()
                    } else {
                        ProgressView()
                            .controlSize(.small)
                        Text(String(format: "正在下載擴充套件（%.1f MB）…", receivedMB))
                            .font(.system(size: 12).monospacedDigit())
                            .foregroundStyle(theme.secondaryText)
                        Spacer(minLength: 0)
                    }
                }
            }
            .padding(.top, 2)

        case .extracting:
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                Text("正在驗證與解壓縮擴充套件…")
                    .font(.system(size: 12))
                    .foregroundStyle(theme.secondaryText)
                Spacer(minLength: 0)
            }
            .padding(.top, 2)

        case .idle, .failed:
            EmptyView()
        }
    }
}

private struct BraveNalaSecureField: View {
    let placeholder: String
    @Binding var text: String
    let theme: BraveNalaTheme
    @Environment(\.prismTypographyMetrics) private var typography

    var body: some View {
        SecureField(placeholder, text: $text)
            .textFieldStyle(.plain)
            .font(typography.font(size: 13))
            .foregroundStyle(theme.primaryText)
            .padding(.horizontal, 11)
            .frame(height: max(34, typography.scaled(34)))
            .background(theme.searchFieldBackground)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .stroke(theme.dropdownBorder, lineWidth: 1)
            )
    }
}

private struct ExtendedSearchEngineBadge: View {
    let engine: ExtendedSearchEngine

    var body: some View {
        ZStack {
            Circle()
                .fill(badgeBackground)
                .frame(width: 22, height: 22)

            Text(badgeGlyph)
                .font(.system(size: 11.5, weight: .bold))
                .foregroundStyle(.white)
        }
    }

    private var badgeBackground: Color {
        switch engine {
        case .google:
            return Color(hex: 0x4285F4)
        case .duckDuckGo:
            return Color(hex: 0xDE5833)
        case .braveSearch:
            return Color(hex: 0xFB542B)
        case .bing:
            return Color(hex: 0x008373)
        case .yahoo:
            return Color(hex: 0x6001D2)
        case .ecosia:
            return Color(hex: 0x36A852)
        case .kagi:
            return Color(hex: 0xFFB319)
        case .startpage:
            return Color(hex: 0x6573FF)
        }
    }

    private var badgeGlyph: String {
        switch engine {
        case .google:
            return "G"
        case .duckDuckGo:
            return "D"
        case .braveSearch:
            return "B"
        case .bing:
            return "b"
        case .yahoo:
            return "Y"
        case .ecosia:
            return "E"
        case .kagi:
            return "K"
        case .startpage:
            return "S"
        }
    }
}

/// Dismissible error / warning banner shown ONLY on genuine failures (never for success confirmations).
private struct BraveNalaDismissibleAlertBanner: View {
    enum Kind {
        case warning
        case error

        var symbolName: String {
            switch self {
            case .warning: return "exclamationmark.triangle.fill"
            case .error: return "exclamationmark.octagon.fill"
            }
        }

        var tint: Color {
            switch self {
            case .warning: return .orange
            case .error: return Color(hex: 0xFF6B6B)
            }
        }
    }

    let kind: Kind
    var title: String? = nil
    let message: String
    let theme: BraveNalaTheme
    let onDismiss: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: kind.symbolName)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(kind.tint)
                .padding(.top, 1)

            VStack(alignment: .leading, spacing: 3) {
                if let title {
                    Text(title)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(theme.primaryText)
                }
                Text(message)
                    .font(.system(size: 12.5))
                    .foregroundStyle(kind == .error ? kind.tint : theme.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 8)

            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(theme.secondaryText)
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("關閉")
            .accessibilityLabel("關閉提示")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(kind.tint.opacity(0.10))
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(kind.tint.opacity(0.24), lineWidth: 1)
        )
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
