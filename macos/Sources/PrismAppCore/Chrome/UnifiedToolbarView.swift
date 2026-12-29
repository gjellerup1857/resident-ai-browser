import AppKit
import PrismCoreBindings

@MainActor
public protocol UnifiedToolbarViewDelegate: AnyObject {
    func toolbarDidRequestBack(_ toolbar: UnifiedToolbarView)
    func toolbarDidRequestForward(_ toolbar: UnifiedToolbarView)
    func toolbarDidRequestReload(_ toolbar: UnifiedToolbarView)
    func toolbarDidRequestStopLoading(_ toolbar: UnifiedToolbarView)
    func toolbarDidClickHome(_ toolbar: UnifiedToolbarView)
    func toolbarDidClickBookmarkButton(_ toolbar: UnifiedToolbarView)
    func toolbar(_ toolbar: UnifiedToolbarView, didSubmitAddressInput input: String)
    func toolbar(_ toolbar: UnifiedToolbarView, didChangeAddressDraft draft: String)
    func toolbar(_ toolbar: UnifiedToolbarView, didSelectOmniboxSuggestion item: OmniboxSuggestionItem)
    func toolbar(_ toolbar: UnifiedToolbarView, didChangeAddressBarFocus focused: Bool)
    func toolbar(_ toolbar: UnifiedToolbarView, didClickShieldsButton anchorView: NSView)
    func toolbarDidClickGuardRelaxedBadge(_ toolbar: UnifiedToolbarView)
    func toolbarDidClickRemoteMcpStatusPill(_ toolbar: UnifiedToolbarView)
    func toolbar(_ toolbar: UnifiedToolbarView, didClickAiToolboxButton anchorView: NSView)
    func toolbar(_ toolbar: UnifiedToolbarView, didClickWorkflowRecorderButton anchorView: NSView)
    func toolbar(_ toolbar: UnifiedToolbarView, didClickMultiAiRelayButton anchorView: NSView)
    func toolbar(_ toolbar: UnifiedToolbarView, didClickExtensionsButton anchorView: NSView)
    func toolbar(_ toolbar: UnifiedToolbarView, didClickPinnedExtension record: ChromeExtensionRecord, anchorView: NSView)
    func toolbar(_ toolbar: UnifiedToolbarView, didRequestUnpinExtension record: ChromeExtensionRecord)
    func toolbar(_ toolbar: UnifiedToolbarView, didRequestOpenExtensionOptions record: ChromeExtensionRecord)
    func toolbar(_ toolbar: UnifiedToolbarView, didRequestRemoveExtension record: ChromeExtensionRecord)
    func toolbarDidRequestManageExtensions(_ toolbar: UnifiedToolbarView)
    func toolbarDidClickSidePanelButton(_ toolbar: UnifiedToolbarView)
    func toolbar(_ toolbar: UnifiedToolbarView, didClickProfileButton anchorView: NSView)
    func toolbarDidClickMainMenu(_ toolbar: UnifiedToolbarView, anchorView: NSView)
    func toolbar(_ toolbar: UnifiedToolbarView, didClickMainMenuButton anchorView: NSView)
    func toolbarDidClickSettingsButton(_ toolbar: UnifiedToolbarView)
    func toolbarDidTriggerEmergencyCancel(_ toolbar: UnifiedToolbarView)
}

public extension UnifiedToolbarViewDelegate {
    func toolbarDidRequestStopLoading(_ toolbar: UnifiedToolbarView) {}
    func toolbarDidClickHome(_ toolbar: UnifiedToolbarView) {}
    func toolbarDidClickBookmarkButton(_ toolbar: UnifiedToolbarView) {}
    func toolbar(_ toolbar: UnifiedToolbarView, didChangeAddressDraft draft: String) {}
    func toolbar(_ toolbar: UnifiedToolbarView, didSelectOmniboxSuggestion item: OmniboxSuggestionItem) {}
    func toolbar(_ toolbar: UnifiedToolbarView, didChangeAddressBarFocus focused: Bool) {}
    func toolbarDidClickRemoteMcpStatusPill(_ toolbar: UnifiedToolbarView) {}
    func toolbar(_ toolbar: UnifiedToolbarView, didClickAiToolboxButton anchorView: NSView) {}
    func toolbar(_ toolbar: UnifiedToolbarView, didClickWorkflowRecorderButton anchorView: NSView) {}
    func toolbar(_ toolbar: UnifiedToolbarView, didClickMultiAiRelayButton anchorView: NSView) {}
    func toolbar(_ toolbar: UnifiedToolbarView, didClickExtensionsButton anchorView: NSView) {}
    func toolbar(_ toolbar: UnifiedToolbarView, didClickPinnedExtension record: ChromeExtensionRecord, anchorView: NSView) {}
    func toolbar(_ toolbar: UnifiedToolbarView, didRequestUnpinExtension record: ChromeExtensionRecord) {}
    func toolbar(_ toolbar: UnifiedToolbarView, didRequestOpenExtensionOptions record: ChromeExtensionRecord) {}
    func toolbar(_ toolbar: UnifiedToolbarView, didRequestRemoveExtension record: ChromeExtensionRecord) {}
    func toolbarDidRequestManageExtensions(_ toolbar: UnifiedToolbarView) {}
    func toolbarDidClickSidePanelButton(_ toolbar: UnifiedToolbarView) {}
    func toolbar(_ toolbar: UnifiedToolbarView, didClickProfileButton anchorView: NSView) {}
    func toolbarDidClickMainMenu(_ toolbar: UnifiedToolbarView, anchorView: NSView) {}
    func toolbar(_ toolbar: UnifiedToolbarView, didClickMainMenuButton anchorView: NSView) {}
}

/// Brave-style Layer 2 native AppKit browser toolbar positioned directly below `TabStripView`.
///
/// Layout (leading starts at `10pt`; no `78pt` traffic-light gutter because tabs occupy Layer 1):
/// - Left navigation group: Back (`‹`), Forward (`›`), Reload/Stop (`↻ / ✕`), and Brave-style outer Bookmark ribbon button.
/// - Center rounded-rectangle Omnibox (`height = 30`, `cornerRadius = 8`, `#737ADE` focus ring):
///   - Adaptive leading badge (`[🛡️ Prism |]` for `prism://settings*`, search icon for `prism://newtab`, lock/globe for web pages).
///   - Smart editable address field with full CJK IME marked-text preservation.
///   - Embedded Prism Shields icon + optional blocked-count badge.
/// - Right control group: Persistent `GUARD RELAXED` warning pill + 44px Side Panel toggle + Main menu (`☰`).
@MainActor
public final class UnifiedToolbarView: NSView, NSTextFieldDelegate {
    public static let toolbarHeight: CGFloat = 42
    public static let leadingEdgeInset: CGFloat = 10

    public weak var delegate: UnifiedToolbarViewDelegate?

    private let backgroundEffect = NSVisualEffectView()
    private let surfaceBackdropView = NSView()
    private let backButton = ToolbarChromeIconButton()
    private let forwardButton = ToolbarChromeIconButton()
    private let reloadButton = ToolbarChromeIconButton()
    private let homeButton = ToolbarChromeIconButton()
    private let bookmarkButton = ToolbarChromeIconButton()
    private var backButtonLeadingConstraint: NSLayoutConstraint?
    private var bookmarkLeadingToReloadConstraint: NSLayoutConstraint?
    private var bookmarkLeadingToHomeConstraint: NSLayoutConstraint?
    private var isTrafficLightInsetActive = false

    private let addressContainer = AddressContainerView()
    private let leadingBadgeStack = NSStackView()
    private let securityIconView = NSImageView()
    private let brandBadgeLabel = NSTextField(labelWithString: "Prism")
    private let brandBadgeDivider = NSView()
    private let addressField = AddressBarTextField()
    private let shieldsButton = NSButton()

    private let rightControlsStack = NSStackView()
    private let incognitoBadgeView = NSView()
    private let incognitoBadgeIcon = NSImageView()
    private let incognitoBadgeLabel = NSTextField(labelWithString: "無痕")
    private let guardRelaxedButton = NSButton()
    private let remoteMcpStatusButton = ToolbarChromeIconButton()
    private let aiToolboxButton = ToolbarChromeIconButton()
    private let workflowRecorderButton = ToolbarChromeIconButton()
    private let multiAiRelayButton = ToolbarChromeIconButton()
    private let pinnedExtensionsStack = NSStackView()
    private let extensionsButton = ToolbarChromeIconButton()
    private let sidePanelButton = ToolbarChromeIconButton()
    private let profileButton = ToolbarProfileAvatarButton()
    private let mainMenuButton = ToolbarChromeIconButton()
    private let bottomSeparator = NSView()

    private var pinnedExtensionRecords: [ChromeExtensionRecord] = []
    private var pinnedExtensionButtonsByID: [String: ToolbarPinnedExtensionButton] = [:]

    private var guardRelaxedState = false
    private var isCurrentlyLoading = false
    private var isSidePanelActive = false
    private var isAiToolboxActive = false
    private var isWorkflowRecordingActive = false
    private var isMultiAiRelayActive = false
    private var isRemoteMcpActive = false
    private var isExtensionStoreInstallAvailable = false
    public private(set) var isAddressFieldFocused = false
    private var currentURL: String = ""
    private let omniboxSuggestionsController = OmniboxSuggestionsDropdownController()
    public private(set) var displayedOmniboxSuggestions: [OmniboxSuggestionItem] = []

    public var isOmniboxSuggestionsVisible: Bool {
        omniboxSuggestionsController.isShown
    }

    private var aiToolboxWidthConstraint: NSLayoutConstraint?
    private var workflowRecorderWidthConstraint: NSLayoutConstraint?

    /// Context menu target kinds for the right-click / Control-click toolbar customization menu.
    public enum ToolbarContextMenuTarget: Sendable, Equatable {
        case aiToolboxButton
        case workflowRecorderButton
        case toolbarArea
    }

    public var onToggleAiToolboxVisibility: ((Bool) -> Void)?
    public var onToggleWorkflowRecorderVisibility: ((Bool) -> Void)?
    public var onOpenToolbarAppearanceSettings: (() -> Void)?

    public private(set) var isCurrentPageBookmarked: Bool = false
    public private(set) var isShieldsBadgeCountVisible: Bool = true
    public private(set) var isHomeButtonVisible: Bool = false
    public private(set) var isAiToolboxButtonVisible: Bool = true
    public private(set) var isWorkflowRecorderButtonVisible: Bool = true
    public private(set) var isIncognitoBadgeVisible: Bool = false
    public private(set) var displayedProfileName: String = BrowserProfile.defaultProfileName
    public private(set) var displayedProfileInitial: String = "個"
    public private(set) var displayedProfileColorHex: UInt32 = BrowserPreferencesStore.defaultProfileAccentColorHex
    public private(set) var isDisplayedProfileGuest: Bool = false

    public var isExtensionStoreInstallHighlighted: Bool {
        isExtensionStoreInstallAvailable
    }

    public var addressText: String {
        get { addressField.stringValue }
        set { addressField.stringValue = newValue }
    }

    public var addressInputControl: NSTextField {
        addressField
    }

    public var isGuardRelaxedBadgeVisible: Bool {
        !guardRelaxedButton.isHidden
    }

    public var isReloadButtonShowingStop: Bool {
        isCurrentlyLoading
    }

    public var displayedShieldBlockedCount: Int = 0 {
        didSet {
            updateShieldsButtonAppearance()
        }
    }

    public var displayedShieldMode: ShieldMode = .standard {
        didSet {
            updateShieldsButtonAppearance()
        }
    }

    public var shieldsAnchorView: NSView {
        shieldsButton
    }

    public var aiToolboxAnchorView: NSView {
        aiToolboxButton
    }

    public var workflowRecorderAnchorView: NSView {
        workflowRecorderButton
    }

    public var multiAiRelayAnchorView: NSView {
        multiAiRelayButton
    }

    public var isRemoteMcpStatusPillVisible: Bool {
        !remoteMcpStatusButton.isHidden
    }

    public var remoteMcpStatusAnchorView: NSView {
        remoteMcpStatusButton
    }

    public var isWorkflowRecordingHighlighted: Bool {
        isWorkflowRecordingActive
    }

    public var extensionsAnchorView: NSView {
        extensionsButton
    }

    /// Ordered IDs of pinned Chrome extensions currently rendered left of the puzzle button.
    public var pinnedExtensionIDs: [String] {
        pinnedExtensionRecords.map(\.id)
    }

    /// Returns the toolbar anchor button for a pinned extension ID, if currently visible.
    public func pinnedExtensionAnchorView(forID id: String) -> NSView? {
        pinnedExtensionButtonsByID[id.lowercased()]
    }

    public var profileAnchorView: NSView {
        profileButton
    }

    public var mainMenuAnchorView: NSView {
        mainMenuButton
    }

    public var backButtonFrame: NSRect {
        backButton.frame
    }

    /// Shifts toolbar navigation buttons right by `TabStripView.trafficLightLeadingInset` (78pt)
    /// when Vertical Tabs mode hides the top horizontal tab strip so macOS traffic lights never overlap.
    public func setTrafficLightInsetEnabled(_ enabled: Bool) {
        guard isTrafficLightInsetActive != enabled else { return }
        isTrafficLightInsetActive = enabled
        backButtonLeadingConstraint?.constant = enabled
            ? TabStripView.trafficLightLeadingInset
            : Self.leadingEdgeInset
        needsLayout = true
    }

    public var isTrafficLightInsetEnabled: Bool {
        isTrafficLightInsetActive
    }

    public override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setupHierarchy()
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    private func setupHierarchy() {
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        setAccessibilityIdentifier("prism.toolbar")

        backgroundEffect.material = .titlebar
        backgroundEffect.blendingMode = .behindWindow
        backgroundEffect.state = .followsWindowActiveState
        backgroundEffect.translatesAutoresizingMaskIntoConstraints = false

        surfaceBackdropView.wantsLayer = true
        surfaceBackdropView.translatesAutoresizingMaskIntoConstraints = false

        configureNavButton(backButton, symbol: "chevron.left", tooltip: "上一頁 (⌘[)", action: #selector(handleBack))
        backButton.setAccessibilityIdentifier("prism.backButton")

        configureNavButton(forwardButton, symbol: "chevron.right", tooltip: "下一頁 (⌘])", action: #selector(handleForward))
        forwardButton.setAccessibilityIdentifier("prism.forwardButton")

        configureNavButton(reloadButton, symbol: "arrow.clockwise", tooltip: "重新整理 (⌘R)", action: #selector(handleReloadOrStop))
        reloadButton.setAccessibilityIdentifier("prism.reloadButton")

        configureNavButton(homeButton, symbol: "house", tooltip: "首頁", action: #selector(handleHomeClicked))
        homeButton.isHidden = true
        homeButton.setAccessibilityIdentifier("prism.homeButton")

        configureNavButton(
            bookmarkButton,
            symbol: "bookmark",
            tooltip: "將此分頁加入書籤 (⌘D)",
            action: #selector(handleBookmarkClicked)
        )
        bookmarkButton.setAccessibilityIdentifier("prism.bookmarkButton")

        // Brave-style rounded-rectangle Omnibox container (`height = 30`, `cornerRadius = 8`).
        addressContainer.wantsLayer = true
        addressContainer.layer?.cornerRadius = 8
        addressContainer.translatesAutoresizingMaskIntoConstraints = false
        addressContainer.setAccessibilityIdentifier("prism.omniboxContainer")
        addressContainer.onEmptyAreaClicked = { [weak self] in
            self?.focusAddressBar()
        }

        securityIconView.image = NSImage(systemSymbolName: "lock.fill", accessibilityDescription: "Connection Security")?
            .withSymbolConfiguration(.init(pointSize: 12, weight: .medium))
        securityIconView.imageScaling = .scaleProportionallyDown
        securityIconView.contentTintColor = ToolbarPalette.secondaryIcon
        securityIconView.translatesAutoresizingMaskIntoConstraints = false

        brandBadgeLabel.font = .systemFont(ofSize: 12.5, weight: .semibold)
        brandBadgeLabel.textColor = ToolbarPalette.brandBadgeText
        brandBadgeLabel.isHidden = true
        brandBadgeLabel.setContentHuggingPriority(.required, for: .horizontal)
        brandBadgeLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        brandBadgeLabel.translatesAutoresizingMaskIntoConstraints = false

        brandBadgeDivider.wantsLayer = true
        brandBadgeDivider.isHidden = true
        brandBadgeDivider.translatesAutoresizingMaskIntoConstraints = false

        leadingBadgeStack.orientation = .horizontal
        leadingBadgeStack.alignment = .centerY
        leadingBadgeStack.spacing = 5
        leadingBadgeStack.translatesAutoresizingMaskIntoConstraints = false
        leadingBadgeStack.setContentHuggingPriority(.required, for: .horizontal)
        leadingBadgeStack.setContentCompressionResistancePriority(.required, for: .horizontal)
        leadingBadgeStack.addArrangedSubview(securityIconView)
        leadingBadgeStack.addArrangedSubview(brandBadgeLabel)
        leadingBadgeStack.addArrangedSubview(brandBadgeDivider)

        addressField.isEditable = true
        addressField.isSelectable = true
        addressField.isBordered = false
        addressField.drawsBackground = false
        addressField.focusRingType = .none
        addressField.font = .systemFont(ofSize: 13)
        addressField.textColor = ToolbarPalette.omniboxText
        addressField.placeholderString = "搜尋或輸入網址"
        addressField.lineBreakMode = .byTruncatingTail
        addressField.usesSingleLineMode = true
        addressField.cell?.isScrollable = true
        addressField.cell?.wraps = false
        addressField.delegate = self
        addressField.translatesAutoresizingMaskIntoConstraints = false
        addressField.setAccessibilityIdentifier("prism.addressBar")
        addressField.onEscapePressed = { [weak self] in
            guard let self else { return }
            self.delegate?.toolbarDidTriggerEmergencyCancel(self)
        }
        addressField.onFocusChanged = { [weak self] focused in
            guard let self else { return }
            self.isAddressFieldFocused = focused
            self.updateAddressContainerAppearance()
            if !focused {
                self.dismissOmniboxSuggestions()
            }
            self.delegate?.toolbar(self, didChangeAddressBarFocus: focused)
        }
        omniboxSuggestionsController.onSelectSuggestion = { [weak self] item in
            guard let self else { return }
            self.dismissOmniboxSuggestions()
            self.addressField.stringValue = item.url
            if let window = self.window {
                window.makeFirstResponder(nil)
            }
            self.delegate?.toolbar(self, didSelectOmniboxSuggestion: item)
        }

        shieldsButton.isBordered = false
        shieldsButton.wantsLayer = true
        shieldsButton.layer?.cornerRadius = 6
        shieldsButton.imagePosition = .imageLeading
        shieldsButton.font = .monospacedDigitSystemFont(ofSize: 11, weight: .semibold)
        shieldsButton.target = self
        shieldsButton.action = #selector(handleShieldsClicked)
        shieldsButton.toolTip = "Prism Shields（廣告與追蹤器防護）"
        shieldsButton.translatesAutoresizingMaskIntoConstraints = false
        shieldsButton.setAccessibilityIdentifier("prism.shieldsButton")
        shieldsButton.setContentHuggingPriority(.required, for: .horizontal)
        shieldsButton.setContentCompressionResistancePriority(.required, for: .horizontal)

        // Incognito window deep-purple capsule badge (shown only in Private/Incognito windows).
        incognitoBadgeView.wantsLayer = true
        incognitoBadgeView.layer?.backgroundColor = NSColor(
            srgbRed: 0x5B / 255.0,
            green: 0x3A / 255.0,
            blue: 0x9E / 255.0,
            alpha: 1.0
        ).cgColor
        incognitoBadgeView.layer?.cornerRadius = 11
        incognitoBadgeView.toolTip = "無痕視窗：瀏覽記錄與 Cookie 不會寫入磁碟"
        incognitoBadgeView.isHidden = true
        incognitoBadgeView.translatesAutoresizingMaskIntoConstraints = false
        incognitoBadgeView.setAccessibilityIdentifier("prism.incognitoBadge")

        incognitoBadgeIcon.image = NSImage(
            systemSymbolName: "eye.slash.fill",
            accessibilityDescription: "無痕模式"
        )?.withSymbolConfiguration(.init(pointSize: 10.5, weight: .semibold))
        incognitoBadgeIcon.contentTintColor = .white
        incognitoBadgeIcon.translatesAutoresizingMaskIntoConstraints = false

        incognitoBadgeLabel.font = .systemFont(ofSize: 11, weight: .semibold)
        incognitoBadgeLabel.textColor = .white
        incognitoBadgeLabel.translatesAutoresizingMaskIntoConstraints = false

        incognitoBadgeView.addSubview(incognitoBadgeIcon)
        incognitoBadgeView.addSubview(incognitoBadgeLabel)

        // Persistent orange-red GUARD RELAXED warning badge (visible whenever security policy is relaxed).
        guardRelaxedButton.wantsLayer = true
        guardRelaxedButton.isBordered = false
        guardRelaxedButton.title = "GUARD RELAXED"
        guardRelaxedButton.image = NSImage(systemSymbolName: "exclamationmark.shield.fill", accessibilityDescription: "Guard Relaxed")
        guardRelaxedButton.imagePosition = .imageLeading
        guardRelaxedButton.contentTintColor = .white
        guardRelaxedButton.attributedTitle = NSAttributedString(
            string: "GUARD RELAXED",
            attributes: [
                .font: NSFont.systemFont(ofSize: 10.5, weight: .bold),
                .foregroundColor: NSColor.white,
            ]
        )
        let warningColor = NSColor.systemOrange.blended(withFraction: 0.42, of: .systemRed) ?? NSColor.systemRed
        guardRelaxedButton.layer?.backgroundColor = warningColor.cgColor
        guardRelaxedButton.layer?.cornerRadius = 6
        guardRelaxedButton.target = self
        guardRelaxedButton.action = #selector(handleGuardRelaxedClicked)
        guardRelaxedButton.toolTip = "Security guard is relaxed in Expert Mode. Click to review Security Settings."
        guardRelaxedButton.isHidden = true
        guardRelaxedButton.translatesAutoresizingMaskIntoConstraints = false
        guardRelaxedButton.setAccessibilityIdentifier("prism.guardRelaxedBadge")

        configureNavButton(
            remoteMcpStatusButton,
            symbol: "antenna.radiowaves.left.and.right",
            tooltip: "Remote MCP 加密隧道已連線，點擊立即一鍵中斷並撤銷所有 Token",
            action: #selector(handleRemoteMcpStatusPillClicked)
        )
        remoteMcpStatusButton.title = ""
        remoteMcpStatusButton.attributedTitle = NSAttributedString(string: "")
        remoteMcpStatusButton.imagePosition = .imageOnly
        remoteMcpStatusButton.isHidden = true
        remoteMcpStatusButton.setAccessibilityIdentifier("prism.remoteMcpStatusPill")

        configureNavButton(
            aiToolboxButton,
            symbol: "wand.and.stars",
            tooltip: "AI 智慧工具箱",
            action: #selector(handleAiToolboxClicked)
        )
        aiToolboxButton.setAccessibilityIdentifier("prism.aiToolboxButton")
        aiToolboxButton.contextMenuProvider = { [weak self] in
            self?.buildToolbarContextMenu(for: .aiToolboxButton)
        }

        configureNavButton(
            workflowRecorderButton,
            symbol: "record.circle",
            tooltip: "操作錄製 / Web-to-MCP",
            action: #selector(handleWorkflowRecorderClicked)
        )
        workflowRecorderButton.setAccessibilityIdentifier("prism.workflowRecorderButton")
        workflowRecorderButton.contextMenuProvider = { [weak self] in
            self?.buildToolbarContextMenu(for: .workflowRecorderButton)
        }

        configureNavButton(
            multiAiRelayButton,
            symbol: "bubble.left.and.bubble.right",
            tooltip: "多 AI 跨分頁互聊（Relay）",
            action: #selector(handleMultiAiRelayClicked)
        )
        multiAiRelayButton.setAccessibilityIdentifier("prism.multiAiRelayButton")

        configureNavButton(
            extensionsButton,
            symbol: "puzzlepiece.extension",
            tooltip: "擴充功能",
            action: #selector(handleExtensionsClicked)
        )
        extensionsButton.setAccessibilityIdentifier("prism.extensionsButton")

        configureNavButton(
            sidePanelButton,
            symbol: "sidebar.right",
            tooltip: "側邊欄",
            action: #selector(handleSidePanelClicked)
        )
        sidePanelButton.setAccessibilityIdentifier("prism.sidePanelToggleButton")

        profileButton.target = self
        profileButton.action = #selector(handleProfileClicked)
        profileButton.setAccessibilityIdentifier("prism.profileButton")
        profileButton.configure(
            name: displayedProfileName,
            initial: displayedProfileInitial,
            accentColorHex: displayedProfileColorHex,
            isGuest: isDisplayedProfileGuest
        )

        configureNavButton(
            mainMenuButton,
            symbol: "line.3.horizontal",
            tooltip: "主選單",
            action: #selector(handleMainMenuClicked)
        )
        mainMenuButton.setAccessibilityIdentifier("prism.mainMenuButton")

        pinnedExtensionsStack.orientation = .horizontal
        pinnedExtensionsStack.alignment = .centerY
        pinnedExtensionsStack.spacing = 4
        pinnedExtensionsStack.detachesHiddenViews = true
        pinnedExtensionsStack.isHidden = true
        pinnedExtensionsStack.translatesAutoresizingMaskIntoConstraints = false
        pinnedExtensionsStack.setAccessibilityIdentifier("prism.pinnedExtensionsStack")

        rightControlsStack.orientation = .horizontal
        rightControlsStack.alignment = .centerY
        rightControlsStack.spacing = 6
        rightControlsStack.detachesHiddenViews = true
        rightControlsStack.translatesAutoresizingMaskIntoConstraints = false
        rightControlsStack.addArrangedSubview(incognitoBadgeView)
        rightControlsStack.addArrangedSubview(guardRelaxedButton)
        rightControlsStack.addArrangedSubview(remoteMcpStatusButton)
        rightControlsStack.addArrangedSubview(aiToolboxButton)
        rightControlsStack.addArrangedSubview(workflowRecorderButton)
        rightControlsStack.addArrangedSubview(multiAiRelayButton)
        rightControlsStack.addArrangedSubview(pinnedExtensionsStack)
        rightControlsStack.addArrangedSubview(extensionsButton)
        rightControlsStack.addArrangedSubview(sidePanelButton)
        rightControlsStack.addArrangedSubview(profileButton)
        rightControlsStack.addArrangedSubview(mainMenuButton)

        bottomSeparator.wantsLayer = true
        bottomSeparator.translatesAutoresizingMaskIntoConstraints = false

        addressContainer.addSubview(leadingBadgeStack)
        addressContainer.addSubview(addressField)
        addressContainer.addSubview(shieldsButton)
        addressContainer.ignoredControl = shieldsButton

        addSubview(backgroundEffect)
        addSubview(surfaceBackdropView)
        addSubview(backButton)
        addSubview(forwardButton)
        addSubview(reloadButton)
        addSubview(homeButton)
        addSubview(bookmarkButton)
        addSubview(addressContainer)
        addSubview(rightControlsStack)
        addSubview(bottomSeparator)

        let bookmarkToReload = bookmarkButton.leadingAnchor.constraint(
            equalTo: reloadButton.trailingAnchor,
            constant: 10
        )
        let bookmarkToHome = bookmarkButton.leadingAnchor.constraint(
            equalTo: homeButton.trailingAnchor,
            constant: 10
        )
        bookmarkLeadingToReloadConstraint = bookmarkToReload
        bookmarkLeadingToHomeConstraint = bookmarkToHome

        let aiWidthConstraint = aiToolboxButton.widthAnchor.constraint(equalToConstant: 28)
        let recorderWidthConstraint = workflowRecorderButton.widthAnchor.constraint(equalToConstant: 28)
        aiToolboxWidthConstraint = aiWidthConstraint
        workflowRecorderWidthConstraint = recorderWidthConstraint

        let backLeading = backButton.leadingAnchor.constraint(
            equalTo: leadingAnchor,
            constant: Self.leadingEdgeInset
        )
        backButtonLeadingConstraint = backLeading

        // Layer 2 starts cleanly at 10pt from the leading edge (traffic lights belong to Layer 1 TabStripView
        // unless Vertical Tabs mode collapses Layer 1, in which case `setTrafficLightInsetEnabled(true)` shifts to 78pt).
        NSLayoutConstraint.activate([
            backgroundEffect.leadingAnchor.constraint(equalTo: leadingAnchor),
            backgroundEffect.trailingAnchor.constraint(equalTo: trailingAnchor),
            backgroundEffect.topAnchor.constraint(equalTo: topAnchor),
            backgroundEffect.bottomAnchor.constraint(equalTo: bottomAnchor),

            surfaceBackdropView.leadingAnchor.constraint(equalTo: leadingAnchor),
            surfaceBackdropView.trailingAnchor.constraint(equalTo: trailingAnchor),
            surfaceBackdropView.topAnchor.constraint(equalTo: topAnchor),
            surfaceBackdropView.bottomAnchor.constraint(equalTo: bottomAnchor),

            backLeading,
            backButton.centerYAnchor.constraint(equalTo: centerYAnchor),
            backButton.widthAnchor.constraint(equalToConstant: 26),
            backButton.heightAnchor.constraint(equalToConstant: 26),

            forwardButton.leadingAnchor.constraint(equalTo: backButton.trailingAnchor, constant: 2),
            forwardButton.centerYAnchor.constraint(equalTo: centerYAnchor),
            forwardButton.widthAnchor.constraint(equalToConstant: 26),
            forwardButton.heightAnchor.constraint(equalToConstant: 26),

            reloadButton.leadingAnchor.constraint(equalTo: forwardButton.trailingAnchor, constant: 2),
            reloadButton.centerYAnchor.constraint(equalTo: centerYAnchor),
            reloadButton.widthAnchor.constraint(equalToConstant: 26),
            reloadButton.heightAnchor.constraint(equalToConstant: 26),

            homeButton.leadingAnchor.constraint(equalTo: reloadButton.trailingAnchor, constant: 2),
            homeButton.centerYAnchor.constraint(equalTo: centerYAnchor),
            homeButton.widthAnchor.constraint(equalToConstant: 26),
            homeButton.heightAnchor.constraint(equalToConstant: 26),

            bookmarkToReload,
            bookmarkButton.centerYAnchor.constraint(equalTo: centerYAnchor),
            bookmarkButton.widthAnchor.constraint(equalToConstant: 26),
            bookmarkButton.heightAnchor.constraint(equalToConstant: 26),

            addressContainer.leadingAnchor.constraint(equalTo: bookmarkButton.trailingAnchor, constant: 6),
            addressContainer.centerYAnchor.constraint(equalTo: centerYAnchor),
            addressContainer.heightAnchor.constraint(equalToConstant: 30),
            addressContainer.trailingAnchor.constraint(equalTo: rightControlsStack.leadingAnchor, constant: -10),

            leadingBadgeStack.leadingAnchor.constraint(equalTo: addressContainer.leadingAnchor, constant: 10),
            leadingBadgeStack.centerYAnchor.constraint(equalTo: addressContainer.centerYAnchor),

            securityIconView.widthAnchor.constraint(equalToConstant: 14),
            securityIconView.heightAnchor.constraint(equalToConstant: 14),

            brandBadgeDivider.widthAnchor.constraint(equalToConstant: 1),
            brandBadgeDivider.heightAnchor.constraint(equalToConstant: 14),

            addressField.leadingAnchor.constraint(equalTo: leadingBadgeStack.trailingAnchor, constant: 7),
            addressField.centerYAnchor.constraint(equalTo: addressContainer.centerYAnchor),
            addressField.trailingAnchor.constraint(equalTo: shieldsButton.leadingAnchor, constant: -6),

            shieldsButton.trailingAnchor.constraint(equalTo: addressContainer.trailingAnchor, constant: -8),
            shieldsButton.centerYAnchor.constraint(equalTo: addressContainer.centerYAnchor),
            shieldsButton.heightAnchor.constraint(equalToConstant: 22),

            incognitoBadgeView.heightAnchor.constraint(equalToConstant: 22),
            incognitoBadgeIcon.leadingAnchor.constraint(equalTo: incognitoBadgeView.leadingAnchor, constant: 8),
            incognitoBadgeIcon.centerYAnchor.constraint(equalTo: incognitoBadgeView.centerYAnchor),
            incognitoBadgeIcon.widthAnchor.constraint(equalToConstant: 13),
            incognitoBadgeIcon.heightAnchor.constraint(equalToConstant: 13),
            incognitoBadgeLabel.leadingAnchor.constraint(equalTo: incognitoBadgeIcon.trailingAnchor, constant: 4),
            incognitoBadgeLabel.trailingAnchor.constraint(equalTo: incognitoBadgeView.trailingAnchor, constant: -8),
            incognitoBadgeLabel.centerYAnchor.constraint(equalTo: incognitoBadgeView.centerYAnchor),

            guardRelaxedButton.heightAnchor.constraint(equalToConstant: 22),
            guardRelaxedButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 118),

            remoteMcpStatusButton.widthAnchor.constraint(equalToConstant: 26),
            remoteMcpStatusButton.heightAnchor.constraint(equalToConstant: 26),

            aiWidthConstraint,
            aiToolboxButton.heightAnchor.constraint(equalToConstant: 26),

            recorderWidthConstraint,
            workflowRecorderButton.heightAnchor.constraint(equalToConstant: 26),

            multiAiRelayButton.widthAnchor.constraint(equalToConstant: 26),
            multiAiRelayButton.heightAnchor.constraint(equalToConstant: 26),

            extensionsButton.widthAnchor.constraint(equalToConstant: 26),
            extensionsButton.heightAnchor.constraint(equalToConstant: 26),

            sidePanelButton.widthAnchor.constraint(equalToConstant: 26),
            sidePanelButton.heightAnchor.constraint(equalToConstant: 26),

            profileButton.widthAnchor.constraint(equalToConstant: 24),
            profileButton.heightAnchor.constraint(equalToConstant: 24),

            mainMenuButton.widthAnchor.constraint(equalToConstant: 26),
            mainMenuButton.heightAnchor.constraint(equalToConstant: 26),

            rightControlsStack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            rightControlsStack.centerYAnchor.constraint(equalTo: centerYAnchor),

            bottomSeparator.leadingAnchor.constraint(equalTo: leadingAnchor),
            bottomSeparator.trailingAnchor.constraint(equalTo: trailingAnchor),
            bottomSeparator.bottomAnchor.constraint(equalTo: bottomAnchor),
            bottomSeparator.heightAnchor.constraint(equalToConstant: 1),
        ])

        applyAppearanceColors()
        updateBookmarkButtonAppearance()
        updateShieldsButtonAppearance()
        updateLeadingOmniboxBadge(for: currentURL)
    }

    public override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyAppearanceColors()
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyAppearanceColors()
    }

    private func configureNavButton(_ button: ToolbarChromeIconButton, symbol: String, tooltip: String, action: Selector) {
        button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: tooltip)?
            .withSymbolConfiguration(.init(pointSize: 13, weight: .medium))
        button.toolTip = tooltip
        button.target = self
        button.action = action
        button.refreshAppearanceColors()
    }

    public func updateNavigationState(
        url: String,
        canGoBack: Bool,
        canGoForward: Bool,
        isLoading: Bool,
        blockedCount: Int,
        shieldMode: ShieldMode,
        forceSyncAddressField: Bool = false
    ) {
        let previousURL = currentURL
        let previousDisplayed = Self.isPrismNewTabURL(previousURL) ? "" : previousURL
        currentURL = url
        isCurrentlyLoading = isLoading
        backButton.isEnabled = canGoBack
        forwardButton.isEnabled = canGoForward
        backButton.refreshAppearanceColors()
        forwardButton.refreshAppearanceColors()
        reloadButton.image = NSImage(
            systemSymbolName: isLoading ? "xmark" : "arrow.clockwise",
            accessibilityDescription: isLoading ? "停止載入" : "重新整理"
        )?.withSymbolConfiguration(.init(pointSize: 13, weight: .medium))
        reloadButton.toolTip = isLoading ? "停止載入 (Esc)" : "重新整理 (⌘R)"
        reloadButton.refreshAppearanceColors()

        let activeEditor = addressField.currentEditor()
        let hasEditorFocus = (activeEditor != nil && window?.firstResponder === activeEditor)
        let editorText = activeEditor?.string ?? addressField.stringValue
        let userTypedUncommittedDraft = hasEditorFocus
            && editorText != previousDisplayed
            && editorText != previousURL
        let urlChangedWithoutUserDraft = hasEditorFocus && !userTypedUncommittedDraft && url != previousURL

        if forceSyncAddressField || urlChangedWithoutUserDraft {
            commitOrEndAddressEditing(syncURL: url)
        } else if !hasEditorFocus {
            if Self.isPrismNewTabURL(url) {
                addressField.stringValue = ""
            } else {
                addressField.stringValue = url
            }
            updateLeadingOmniboxBadge(for: url)
        } else {
            updateLeadingOmniboxBadge(for: url)
        }

        displayedShieldBlockedCount = blockedCount
        displayedShieldMode = shieldMode
    }

    /// Ends active omnibox editing / selection focus cleanly and optionally synchronizes the displayed URL.
    public func commitOrEndAddressEditing(syncURL: String? = nil) {
        dismissOmniboxSuggestions()
        if let window {
            if let editor = addressField.currentEditor(), window.firstResponder === editor {
                window.makeFirstResponder(nil)
            }
            if addressField.currentEditor() != nil {
                window.endEditing(for: addressField)
            }
        }
        isAddressFieldFocused = false
        updateAddressContainerAppearance()
        if let syncURL {
            currentURL = syncURL
            if Self.isPrismNewTabURL(syncURL) {
                addressField.stringValue = ""
            } else {
                addressField.stringValue = syncURL
            }
            updateLeadingOmniboxBadge(for: syncURL)
        }
    }

    /// Updates the Brave-style outer bookmark ribbon button state (outline vs purple-blue filled).
    public func setCurrentPageBookmarked(_ bookmarked: Bool) {
        isCurrentPageBookmarked = bookmarked
        updateBookmarkButtonAppearance()
    }

    /// Controls whether the Prism Shields button displays its blocked-tracker count badge.
    public func setShieldsBadgeCountVisible(_ visible: Bool) {
        isShieldsBadgeCountVisible = visible
        updateShieldsButtonAppearance()
    }

    /// Controls whether the optional Home (`house`) button is visible beside Reload.
    public func setHomeButtonVisible(_ visible: Bool) {
        isHomeButtonVisible = visible
        homeButton.isHidden = !visible
        bookmarkLeadingToReloadConstraint?.isActive = !visible
        bookmarkLeadingToHomeConstraint?.isActive = visible
        needsLayout = true
    }

    /// Shows or hides the AI Toolbox (`wand.and.stars`) button cleanly via its 28pt/0pt width constraint and spacing.
    public func setAiToolboxButtonVisible(_ visible: Bool) {
        isAiToolboxButtonVisible = visible
        aiToolboxButton.isHidden = !visible
        aiToolboxWidthConstraint?.constant = visible ? 28 : 0
        rightControlsStack.setCustomSpacing(visible ? 6 : 0, after: aiToolboxButton)
        needsLayout = true
        layoutSubtreeIfNeeded()
    }

    /// Shows or hides the Workflow Recorder (`record.circle`) button cleanly via its 28pt/0pt width constraint and spacing.
    public func setWorkflowRecorderButtonVisible(_ visible: Bool) {
        isWorkflowRecorderButtonVisible = visible
        workflowRecorderButton.isHidden = !visible
        workflowRecorderWidthConstraint?.constant = visible ? 28 : 0
        rightControlsStack.setCustomSpacing(visible ? 6 : 0, after: workflowRecorderButton)
        needsLayout = true
        layoutSubtreeIfNeeded()
    }

    /// Builds the native AppKit right-click / Control-click context menu for toolbar button visibility customization.
    public func buildToolbarContextMenu(for target: ToolbarContextMenuTarget = .toolbarArea) -> NSMenu {
        let menu = NSMenu(title: "工具列自訂")
        menu.autoenablesItems = false

        switch target {
        case .aiToolboxButton:
            let hideItem = NSMenuItem(
                title: "隱藏「AI 智慧工具箱」按鈕",
                action: #selector(handleContextHideAiToolbox),
                keyEquivalent: ""
            )
            hideItem.target = self
            menu.addItem(hideItem)
            menu.addItem(.separator())
        case .workflowRecorderButton:
            let hideItem = NSMenuItem(
                title: "隱藏「操作錄製與工具」按鈕",
                action: #selector(handleContextHideWorkflowRecorder),
                keyEquivalent: ""
            )
            hideItem.target = self
            menu.addItem(hideItem)
            menu.addItem(.separator())
        case .toolbarArea:
            break
        }

        let toggleAiItem = NSMenuItem(
            title: "顯示 AI 智慧工具箱按鈕",
            action: #selector(handleContextToggleAiToolbox),
            keyEquivalent: ""
        )
        toggleAiItem.target = self
        toggleAiItem.state = isAiToolboxButtonVisible ? .on : .off
        menu.addItem(toggleAiItem)

        let toggleRecorderItem = NSMenuItem(
            title: "顯示操作錄製按鈕",
            action: #selector(handleContextToggleWorkflowRecorder),
            keyEquivalent: ""
        )
        toggleRecorderItem.target = self
        toggleRecorderItem.state = isWorkflowRecorderButtonVisible ? .on : .off
        menu.addItem(toggleRecorderItem)

        menu.addItem(.separator())

        let customizeItem = NSMenuItem(
            title: "自訂工具列…",
            action: #selector(handleContextOpenAppearanceSettings),
            keyEquivalent: ""
        )
        customizeItem.target = self
        menu.addItem(customizeItem)

        return menu
    }

    public override func menu(for event: NSEvent) -> NSMenu? {
        let localPoint = convert(event.locationInWindow, from: nil)
        if addressContainer.frame.contains(localPoint) {
            return super.menu(for: event)
        }
        return buildToolbarContextMenu(for: .toolbarArea)
    }

    public override func rightMouseDown(with event: NSEvent) {
        let localPoint = convert(event.locationInWindow, from: nil)
        if addressContainer.frame.contains(localPoint) {
            super.rightMouseDown(with: event)
            return
        }
        let contextMenu = buildToolbarContextMenu(for: .toolbarArea)
        NSMenu.popUpContextMenu(contextMenu, with: event, for: self)
    }

    /// Shows or hides the deep-purple `無痕` pill badge for incognito/private browser windows.
    public func setIncognitoMode(_ enabled: Bool) {
        isIncognitoBadgeVisible = enabled
        incognitoBadgeView.isHidden = !enabled
        profileButton.isHidden = enabled
        needsLayout = true
    }

    /// Highlights the toolbar Extensions button when the active tab is a Chrome Web Store detail page.
    public func setExtensionStoreInstallAvailable(_ available: Bool, extensionName: String? = nil) {
        isExtensionStoreInstallAvailable = available
        extensionsButton.isHighlightedActive = available
        extensionsButton.customTintColor = available ? ToolbarPalette.prismOrange : nil
        if available {
            let suffix = (extensionName?.isEmpty == false) ? "：\(extensionName!)" : ""
            extensionsButton.toolTip = "可安裝 Chrome 擴充功能\(suffix)"
        } else {
            extensionsButton.toolTip = "擴充功能"
        }
        extensionsButton.refreshAppearanceColors()
    }

    /// Updates the Brave-style pinned extension action strip placed directly left of `extensionsButton`.
    public func updatePinnedExtensions(_ extensions: [ChromeExtensionRecord]) {
        pinnedExtensionRecords = extensions

        for existing in pinnedExtensionsStack.arrangedSubviews {
            pinnedExtensionsStack.removeArrangedSubview(existing)
            existing.removeFromSuperview()
        }
        pinnedExtensionButtonsByID.removeAll()

        guard !extensions.isEmpty else {
            pinnedExtensionsStack.isHidden = true
            needsLayout = true
            return
        }

        pinnedExtensionsStack.isHidden = false
        for record in extensions {
            let button = ToolbarPinnedExtensionButton(record: record)
            button.setAccessibilityIdentifier("prism.pinnedExtension.\(record.id)")
            button.onLeftClick = { [weak self, weak button] in
                guard let self, let button else { return }
                self.delegate?.toolbar(self, didClickPinnedExtension: record, anchorView: button)
            }
            button.contextMenuProvider = { [weak self] in
                self?.buildPinnedExtensionContextMenu(for: record)
            }
            pinnedExtensionsStack.addArrangedSubview(button)
            NSLayoutConstraint.activate([
                button.widthAnchor.constraint(equalToConstant: 26),
                button.heightAnchor.constraint(equalToConstant: 26),
            ])
            pinnedExtensionButtonsByID[record.id.lowercased()] = button
        }
        needsLayout = true
    }

    /// Builds the native AppKit right-click context menu for a pinned extension toolbar icon.
    public func buildPinnedExtensionContextMenu(for record: ChromeExtensionRecord) -> NSMenu {
        let menu = NSMenu(title: record.name)
        menu.autoenablesItems = false

        let titleItem = NSMenuItem(title: record.name, action: nil, keyEquivalent: "")
        titleItem.isEnabled = false
        menu.addItem(titleItem)
        menu.addItem(.separator())

        let unpinItem = NSMenuItem(
            title: "取消釘選",
            action: #selector(handlePinnedExtensionUnpin(_:)),
            keyEquivalent: ""
        )
        unpinItem.target = self
        unpinItem.representedObject = record.id
        menu.addItem(unpinItem)

        let optionsItem = NSMenuItem(
            title: "選項",
            action: #selector(handlePinnedExtensionOptions(_:)),
            keyEquivalent: ""
        )
        optionsItem.target = self
        optionsItem.representedObject = record.id
        optionsItem.isEnabled = record.optionsPage != nil
        menu.addItem(optionsItem)

        let removeItem = NSMenuItem(
            title: "從 Prism 移除",
            action: #selector(handlePinnedExtensionRemove(_:)),
            keyEquivalent: ""
        )
        removeItem.target = self
        removeItem.representedObject = record.id
        menu.addItem(removeItem)

        menu.addItem(.separator())

        let manageItem = NSMenuItem(
            title: "管理擴充功能",
            action: #selector(handlePinnedExtensionManage),
            keyEquivalent: ""
        )
        manageItem.target = self
        menu.addItem(manageItem)

        return menu
    }

    /// Testable action trigger simulating a left-click on a pinned extension icon.
    @discardableResult
    public func simulatePinnedExtensionClick(id: String) -> Bool {
        let normalized = id.lowercased()
        guard let record = pinnedExtensionRecords.first(where: { $0.id.lowercased() == normalized }),
              let button = pinnedExtensionButtonsByID[normalized]
        else {
            return false
        }
        delegate?.toolbar(self, didClickPinnedExtension: record, anchorView: button)
        return true
    }

    /// Updates the right-side circular user profile avatar button with the active profile's initial and color.
    public func updateProfileDisplay(
        name: String,
        initial: String,
        accentColorHex: UInt32,
        isGuest: Bool = false
    ) {
        displayedProfileName = name
        displayedProfileInitial = initial
        displayedProfileColorHex = accentColorHex
        isDisplayedProfileGuest = isGuest
        profileButton.configure(
            name: name,
            initial: initial,
            accentColorHex: accentColorHex,
            isGuest: isGuest
        )
    }

    /// Updates visual highlight of the Side Panel toggle button when the 44px rail opens or closes.
    public func setSidePanelActive(_ active: Bool) {
        isSidePanelActive = active
        sidePanelButton.isHighlightedActive = active
        sidePanelButton.refreshAppearanceColors()
    }

    /// Updates visual highlight of the native AI Toolbox toolbar button.
    public func setAiToolboxActive(_ active: Bool) {
        isAiToolboxActive = active
        aiToolboxButton.isHighlightedActive = active
        aiToolboxButton.refreshAppearanceColors()
    }

    /// Updates visual highlight of the Multi-AI Tab Relay toolbar button.
    public func setMultiAiRelayActive(_ active: Bool) {
        isMultiAiRelayActive = active
        multiAiRelayButton.isHighlightedActive = active
        multiAiRelayButton.refreshAppearanceColors()
    }

    /// Updates visibility and tooltip of the Remote MCP Kill-Switch toolbar icon button.
    public func setRemoteMcpTunnelStatus(isActive: Bool, clientCount: Int = 0, publicHost: String? = nil) {
        isRemoteMcpActive = isActive
        remoteMcpStatusButton.isHidden = !isActive
        remoteMcpStatusButton.title = ""
        remoteMcpStatusButton.attributedTitle = NSAttributedString(string: "")
        remoteMcpStatusButton.imagePosition = .imageOnly
        remoteMcpStatusButton.isHighlightedActive = false
        remoteMcpStatusButton.customTintColor = nil
        remoteMcpStatusButton.refreshAppearanceColors()

        let clampedClients = max(0, clientCount)
        if let host = publicHost, !host.isEmpty {
            if clampedClients > 0 {
                remoteMcpStatusButton.toolTip = "Remote MCP 隧道連線中（\(host) · \(clampedClients) 個活躍連線），點擊立即中斷並撤銷所有遠端 Token"
            } else {
                remoteMcpStatusButton.toolTip = "Remote MCP 隧道連線中（\(host)），點擊立即中斷並撤銷所有遠端 Token"
            }
        } else if clampedClients > 0 {
            remoteMcpStatusButton.toolTip = "Remote MCP 加密隧道已連線（\(clampedClients) 個活躍連線），點擊立即一鍵中斷並撤銷所有 Token"
        } else {
            remoteMcpStatusButton.toolTip = "Remote MCP 加密隧道已連線，點擊立即一鍵中斷並撤銷所有 Token"
        }
        needsLayout = true
    }

    /// Updates the native Watch-Me-Once / Web-to-MCP toolbar button with a red recording dot while active.
    public func setWorkflowRecordingActive(_ recording: Bool) {
        isWorkflowRecordingActive = recording
        workflowRecorderButton.image = NSImage(
            systemSymbolName: recording ? "record.circle.fill" : "record.circle",
            accessibilityDescription: recording ? "錄製中" : "操作錄製 / Web-to-MCP"
        )?.withSymbolConfiguration(.init(pointSize: 13, weight: .medium))
        workflowRecorderButton.isHighlightedActive = recording
        workflowRecorderButton.customTintColor = recording ? NSColor.systemRed : nil
        workflowRecorderButton.toolTip = recording ? "錄製中：點擊檢視或停止操作錄製" : "操作錄製 / Web-to-MCP"
        workflowRecorderButton.refreshAppearanceColors()
    }

    public func setGuardRelaxedVisible(_ relaxed: Bool, animated: Bool = true) {
        guardRelaxedState = relaxed
        let shouldAnimate = animated
            && (window?.isVisible == true)
            && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion

        if !shouldAnimate {
            guardRelaxedButton.isHidden = !relaxed
            guardRelaxedButton.alphaValue = relaxed ? 1.0 : 0.0
            return
        }

        if relaxed {
            guardRelaxedButton.alphaValue = 0.0
            guardRelaxedButton.isHidden = false
            PrismMotion.animate(duration: PrismMotion.fastDuration) {
                self.guardRelaxedButton.animator().alphaValue = 1.0
            }
        } else {
            PrismMotion.animate(duration: PrismMotion.fastDuration, changes: {
                self.guardRelaxedButton.animator().alphaValue = 0.0
            }, completion: {
                guard !self.guardRelaxedState else { return }
                self.guardRelaxedButton.isHidden = true
            })
        }
    }

    public func focusAddressBar() {
        delegate?.toolbar(self, didChangeAddressBarFocus: true)
        window?.makeFirstResponder(addressField)
        addressField.selectText(nil)
    }

    /// Updates the native non-activating Omnibox suggestion dropdown beneath `addressContainer`.
    /// When `show` is `false` or `items` is empty, the dropdown is immediately hidden and never shown.
    public func updateOmniboxSuggestions(_ items: [OmniboxSuggestionItem], show: Bool) {
        guard show, !items.isEmpty, isAddressFieldFocused else {
            dismissOmniboxSuggestions()
            return
        }
        displayedOmniboxSuggestions = items
        omniboxSuggestionsController.present(items: items, anchoredTo: addressContainer)
    }

    /// Hides the native Omnibox suggestions dropdown cleanly.
    public func dismissOmniboxSuggestions() {
        displayedOmniboxSuggestions = []
        omniboxSuggestionsController.close()
    }

    // MARK: - Testable Action Triggers

    public func simulateReloadOrStopClick() {
        handleReloadOrStop()
    }

    public func simulateHomeButtonClick() {
        handleHomeClicked()
    }

    public func simulateBookmarkButtonClick() {
        handleBookmarkClicked()
    }

    public func simulateSidePanelToggleClick() {
        handleSidePanelClicked()
    }

    public func simulateExtensionsButtonClick() {
        handleExtensionsClicked()
    }

    public func simulateAiToolboxButtonClick() {
        handleAiToolboxClicked()
    }

    public func simulateWorkflowRecorderButtonClick() {
        handleWorkflowRecorderClicked()
    }

    public func simulateMultiAiRelayButtonClick() {
        handleMultiAiRelayClicked()
    }

    public func simulateRemoteMcpStatusPillClick() {
        handleRemoteMcpStatusPillClicked()
    }

    public func simulateProfileButtonClick() {
        handleProfileClicked()
    }

    public func simulateMainMenuClick() {
        handleMainMenuClicked()
    }

    // MARK: - Appearance & Visual Helpers

    private static func isPrismSettingsURL(_ url: String) -> Bool {
        url.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().hasPrefix("prism://settings")
    }

    private static func isPrismNewTabURL(_ url: String) -> Bool {
        let lower = url.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return lower == "prism://newtab" || lower == "prism://newtab/"
    }

    private func applyAppearanceColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            self.surfaceBackdropView.layer?.backgroundColor = ToolbarPalette.toolbarBackground.cgColor
            self.bottomSeparator.layer?.backgroundColor = ToolbarPalette.bottomSeparator.cgColor
            self.brandBadgeDivider.layer?.backgroundColor = ToolbarPalette.brandBadgeDivider.cgColor
        }

        addressField.textColor = ToolbarPalette.omniboxText
        addressField.placeholderAttributedString = NSAttributedString(
            string: "搜尋或輸入網址",
            attributes: [
                .font: NSFont.systemFont(ofSize: 13),
                .foregroundColor: ToolbarPalette.omniboxPlaceholder,
            ]
        )
        brandBadgeLabel.textColor = ToolbarPalette.brandBadgeText

        backButton.refreshAppearanceColors()
        forwardButton.refreshAppearanceColors()
        reloadButton.refreshAppearanceColors()
        homeButton.refreshAppearanceColors()
        remoteMcpStatusButton.refreshAppearanceColors()
        aiToolboxButton.refreshAppearanceColors()
        workflowRecorderButton.refreshAppearanceColors()
        multiAiRelayButton.refreshAppearanceColors()
        for pinnedButton in pinnedExtensionButtonsByID.values {
            pinnedButton.refreshAppearanceColors()
        }
        extensionsButton.refreshAppearanceColors()
        sidePanelButton.refreshAppearanceColors()
        profileButton.refreshAppearanceColors()
        mainMenuButton.refreshAppearanceColors()

        updateBookmarkButtonAppearance()
        updateAddressContainerAppearance()
        updateLeadingOmniboxBadge(for: currentURL)
        updateShieldsButtonAppearance()
    }

    private func updateAddressContainerAppearance() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            self.addressContainer.layer?.backgroundColor = ToolbarPalette.omniboxBackground.cgColor
            self.addressContainer.layer?.borderWidth = self.isAddressFieldFocused ? 1.5 : 1.0
            self.addressContainer.layer?.borderColor = self.isAddressFieldFocused
                ? ToolbarPalette.omniboxFocusBorder.cgColor
                : ToolbarPalette.omniboxIdleBorder.cgColor
        }
    }

    private func updateLeadingOmniboxBadge(for url: String) {
        if AddressBarInputResolver.isViewSourceURL(url) {
            securityIconView.image = NSImage(
                systemSymbolName: "chevron.left.forwardslash.chevron.right",
                accessibilityDescription: "檢視網頁原始碼"
            )?.withSymbolConfiguration(.init(pointSize: 11.5, weight: .semibold))
            securityIconView.contentTintColor = ToolbarPalette.newTabSearchIcon
            brandBadgeLabel.isHidden = true
            brandBadgeDivider.isHidden = true
        } else if Self.isPrismSettingsURL(url)
            || AddressBarInputResolver.isHistoryURL(url)
            || AddressBarInputResolver.isBookmarksURL(url)
            || AddressBarInputResolver.isDownloadsURL(url)
        {
            securityIconView.image = NSImage(
                systemSymbolName: "shield.lefthalf.filled",
                accessibilityDescription: "Prism 內部頁面"
            )?.withSymbolConfiguration(.init(pointSize: 13, weight: .semibold))
            securityIconView.contentTintColor = ToolbarPalette.prismOrange
            brandBadgeLabel.isHidden = false
            brandBadgeDivider.isHidden = false
        } else if Self.isPrismNewTabURL(url) {
            securityIconView.image = NSImage(
                systemSymbolName: "magnifyingglass",
                accessibilityDescription: "搜尋或輸入網址"
            )?.withSymbolConfiguration(.init(pointSize: 12, weight: .medium))
            securityIconView.contentTintColor = ToolbarPalette.newTabSearchIcon
            brandBadgeLabel.isHidden = true
            brandBadgeDivider.isHidden = true
        } else {
            let isSecure = AddressBarInputResolver.isSecureTransport(url)
            securityIconView.image = NSImage(
                systemSymbolName: isSecure ? "lock.fill" : "globe",
                accessibilityDescription: isSecure ? "HTTPS 安全連線" : "非 HTTPS 連線"
            )?.withSymbolConfiguration(.init(pointSize: 11.5, weight: .medium))
            securityIconView.contentTintColor = isSecure ? ToolbarPalette.secureLock : ToolbarPalette.secondaryIcon
            brandBadgeLabel.isHidden = true
            brandBadgeDivider.isHidden = true
        }
    }

    private func updateBookmarkButtonAppearance() {
        let symbolName = isCurrentPageBookmarked ? "bookmark.fill" : "bookmark"
        bookmarkButton.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: "書籤")?
            .withSymbolConfiguration(.init(pointSize: 13, weight: .medium))
        bookmarkButton.customTintColor = isCurrentPageBookmarked ? ToolbarPalette.bookmarkedTint : nil
        bookmarkButton.toolTip = isCurrentPageBookmarked ? "編輯此分頁書籤 (⌘D)" : "將此分頁加入書籤 (⌘D)"
        bookmarkButton.refreshAppearanceColors()
    }

    private func updateShieldsButtonAppearance() {
        let symbolName: String
        let tintColor: NSColor
        switch displayedShieldMode {
        case .standard:
            symbolName = "shield.lefthalf.filled"
            tintColor = displayedShieldBlockedCount > 0
                ? ToolbarPalette.prismOrange
                : ToolbarPalette.shieldsNeutralTint
        case .aggressive:
            symbolName = "checkmark.shield.fill"
            tintColor = ToolbarPalette.shieldsAggressiveTint
        case .paused:
            symbolName = "shield.slash"
            tintColor = ToolbarPalette.shieldsPausedTint
        }

        shieldsButton.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: "Prism Shields")?
            .withSymbolConfiguration(.init(pointSize: 13, weight: .medium))
        shieldsButton.contentTintColor = tintColor

        let showCount = isShieldsBadgeCountVisible && displayedShieldBlockedCount > 0
        if showCount {
            shieldsButton.attributedTitle = NSAttributedString(
                string: " \(displayedShieldBlockedCount) ",
                attributes: [
                    .font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .semibold),
                    .foregroundColor: ToolbarPalette.shieldsCountText,
                ]
            )
        } else {
            shieldsButton.attributedTitle = NSAttributedString(string: "")
            shieldsButton.title = ""
        }

        effectiveAppearance.performAsCurrentDrawingAppearance {
            self.shieldsButton.layer?.backgroundColor = showCount
                ? ToolbarPalette.shieldsCountBadgeBackground.cgColor
                : NSColor.clear.cgColor
        }
    }

    // MARK: - NSTextFieldDelegate

    public func controlTextDidChange(_ obj: Notification) {
        guard (obj.object as? NSTextField) === addressField else { return }
        if let editor = addressField.currentEditor() as? NSTextView, editor.hasMarkedText() {
            return
        }
        delegate?.toolbar(self, didChangeAddressDraft: addressField.stringValue)
    }

    public func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if commandSelector == #selector(NSResponder.moveDown(_:)), omniboxSuggestionsController.isShown {
            if !textView.hasMarkedText() {
                omniboxSuggestionsController.moveSelection(delta: 1)
                return true
            }
        }
        if commandSelector == #selector(NSResponder.moveUp(_:)), omniboxSuggestionsController.isShown {
            if !textView.hasMarkedText() {
                omniboxSuggestionsController.moveSelection(delta: -1)
                return true
            }
        }
        if commandSelector == #selector(NSResponder.insertNewline(_:))
            || commandSelector == #selector(NSResponder.insertNewlineIgnoringFieldEditor(_:))
        {
            // Never intercept Return while an IME (Bopomofo/Cangjie/Pinyin/Japanese) is composing marked text.
            if textView.hasMarkedText() {
                return false
            }

            if let selectedItem = omniboxSuggestionsController.selectedSuggestion {
                dismissOmniboxSuggestions()
                addressField.stringValue = selectedItem.url
                if let window {
                    if window.firstResponder === textView || window.firstResponder === addressField.currentEditor() {
                        window.makeFirstResponder(nil)
                    }
                    if addressField.currentEditor() != nil {
                        window.endEditing(for: addressField)
                    }
                }
                delegate?.toolbar(self, didSelectOmniboxSuggestion: selectedItem)
                return true
            }

            dismissOmniboxSuggestions()
            let rawInput = textView.string
            addressField.stringValue = rawInput

            if let window {
                if window.firstResponder === textView || window.firstResponder === addressField.currentEditor() {
                    window.makeFirstResponder(nil)
                }
                if addressField.currentEditor() != nil {
                    window.endEditing(for: addressField)
                }
            }

            delegate?.toolbar(self, didSubmitAddressInput: rawInput)
            return true
        }
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            if textView.hasMarkedText() {
                return false
            }
            if omniboxSuggestionsController.isShown {
                dismissOmniboxSuggestions()
                return true
            }
            delegate?.toolbarDidTriggerEmergencyCancel(self)
            return false
        }
        return false
    }

    // MARK: - Actions

    @objc private func handleBack() {
        delegate?.toolbarDidRequestBack(self)
    }

    @objc private func handleForward() {
        delegate?.toolbarDidRequestForward(self)
    }

    @objc private func handleReloadOrStop() {
        if isCurrentlyLoading {
            delegate?.toolbarDidRequestStopLoading(self)
        } else {
            delegate?.toolbarDidRequestReload(self)
        }
    }

    @objc private func handleHomeClicked() {
        delegate?.toolbarDidClickHome(self)
    }

    @objc private func handleBookmarkClicked() {
        delegate?.toolbarDidClickBookmarkButton(self)
    }

    @objc private func handleShieldsClicked() {
        delegate?.toolbar(self, didClickShieldsButton: shieldsButton)
    }

    @objc private func handleGuardRelaxedClicked() {
        delegate?.toolbarDidClickGuardRelaxedBadge(self)
    }

    @objc private func handleRemoteMcpStatusPillClicked() {
        delegate?.toolbarDidClickRemoteMcpStatusPill(self)
    }

    @objc private func handleExtensionsClicked() {
        delegate?.toolbar(self, didClickExtensionsButton: extensionsButton)
    }

    @objc private func handleAiToolboxClicked() {
        delegate?.toolbar(self, didClickAiToolboxButton: aiToolboxButton)
    }

    @objc private func handleWorkflowRecorderClicked() {
        delegate?.toolbar(self, didClickWorkflowRecorderButton: workflowRecorderButton)
    }

    @objc private func handleMultiAiRelayClicked() {
        delegate?.toolbar(self, didClickMultiAiRelayButton: multiAiRelayButton)
    }

    @objc private func handleSidePanelClicked() {
        delegate?.toolbarDidClickSidePanelButton(self)
    }

    @objc private func handleProfileClicked() {
        delegate?.toolbar(self, didClickProfileButton: profileButton)
    }

    @objc private func handleMainMenuClicked() {
        delegate?.toolbarDidClickMainMenu(self, anchorView: mainMenuButton)
    }

    @objc private func handleContextHideAiToolbox() {
        setAiToolboxButtonVisible(false)
        onToggleAiToolboxVisibility?(false)
    }

    @objc private func handleContextHideWorkflowRecorder() {
        setWorkflowRecorderButtonVisible(false)
        onToggleWorkflowRecorderVisibility?(false)
    }

    @objc private func handleContextToggleAiToolbox() {
        let next = !isAiToolboxButtonVisible
        setAiToolboxButtonVisible(next)
        onToggleAiToolboxVisibility?(next)
    }

    @objc private func handleContextToggleWorkflowRecorder() {
        let next = !isWorkflowRecorderButtonVisible
        setWorkflowRecorderButtonVisible(next)
        onToggleWorkflowRecorderVisibility?(next)
    }

    @objc private func handleContextOpenAppearanceSettings() {
        onOpenToolbarAppearanceSettings?()
    }

    @objc private func handlePinnedExtensionUnpin(_ sender: NSMenuItem) {
        guard let extID = sender.representedObject as? String,
              let record = pinnedExtensionRecords.first(where: { $0.id == extID })
        else {
            return
        }
        delegate?.toolbar(self, didRequestUnpinExtension: record)
    }

    @objc private func handlePinnedExtensionOptions(_ sender: NSMenuItem) {
        guard let extID = sender.representedObject as? String,
              let record = pinnedExtensionRecords.first(where: { $0.id == extID })
        else {
            return
        }
        delegate?.toolbar(self, didRequestOpenExtensionOptions: record)
    }

    @objc private func handlePinnedExtensionRemove(_ sender: NSMenuItem) {
        guard let extID = sender.representedObject as? String,
              let record = pinnedExtensionRecords.first(where: { $0.id == extID })
        else {
            return
        }
        delegate?.toolbar(self, didRequestRemoveExtension: record)
    }

    @objc private func handlePinnedExtensionManage() {
        delegate?.toolbarDidRequestManageExtensions(self)
    }
}

// MARK: - Dynamic Brave-Aligned Toolbar Palette

private enum ToolbarPalette {
    private static func dynamic(dark: NSColor, light: NSColor) -> NSColor {
        NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            return isDark ? dark : light
        }
    }

    /// Layer 2 toolbar background: Dark `#282A30`, Light `#FFFFFF`.
    static let toolbarBackground = dynamic(
        dark: NSColor(srgbRed: 0x28 / 255.0, green: 0x2A / 255.0, blue: 0x30 / 255.0, alpha: 1.0),
        light: NSColor.white
    )

    /// Bottom hairline separator: Dark `white 0.07`, Light `black 0.08`.
    static let bottomSeparator = dynamic(
        dark: NSColor.white.withAlphaComponent(0.07),
        light: NSColor.black.withAlphaComponent(0.08)
    )

    /// Omnibox container fill: Dark `#1B1C20`, Light `#F1F3F5`.
    static let omniboxBackground = dynamic(
        dark: NSColor(srgbRed: 0x1B / 255.0, green: 0x1C / 255.0, blue: 0x20 / 255.0, alpha: 1.0),
        light: NSColor(srgbRed: 0xF1 / 255.0, green: 0xF3 / 255.0, blue: 0xF5 / 255.0, alpha: 1.0)
    )

    /// Omnibox idle border: Dark `white 0.09`, Light `black 0.10`.
    static let omniboxIdleBorder = dynamic(
        dark: NSColor.white.withAlphaComponent(0.09),
        light: NSColor.black.withAlphaComponent(0.10)
    )

    /// Brave signature purple-blue focus ring (`#737ADE`).
    static let omniboxFocusBorder = NSColor(srgbRed: 0.451, green: 0.478, blue: 0.871, alpha: 1.0)

    /// Prism brand orange-red (`#FB542B`).
    static let prismOrange = NSColor(srgbRed: 0xFB / 255.0, green: 0x54 / 255.0, blue: 0x2B / 255.0, alpha: 1.0)

    /// Bookmarked ribbon highlight (`#95A2FF` in dark mode).
    static let bookmarkedTint = dynamic(
        dark: NSColor(srgbRed: 0x95 / 255.0, green: 0xA2 / 255.0, blue: 0xFF / 255.0, alpha: 1.0),
        light: NSColor(srgbRed: 0x5B / 255.0, green: 0x65 / 255.0, blue: 0xD6 / 255.0, alpha: 1.0)
    )

    static let omniboxText = dynamic(
        dark: NSColor(srgbRed: 0xEC / 255.0, green: 0xEE / 255.0, blue: 0xF2 / 255.0, alpha: 1.0),
        light: NSColor(srgbRed: 0x1D / 255.0, green: 0x1F / 255.0, blue: 0x24 / 255.0, alpha: 1.0)
    )

    static let omniboxPlaceholder = dynamic(
        dark: NSColor(srgbRed: 0x7E / 255.0, green: 0x82 / 255.0, blue: 0x8F / 255.0, alpha: 1.0),
        light: NSColor(srgbRed: 0x73 / 255.0, green: 0x77 / 255.0, blue: 0x82 / 255.0, alpha: 1.0)
    )

    static let brandBadgeText = dynamic(
        dark: NSColor(srgbRed: 0xEE / 255.0, green: 0xF0 / 255.0, blue: 0xF4 / 255.0, alpha: 1.0),
        light: NSColor(srgbRed: 0x22 / 255.0, green: 0x24 / 255.0, blue: 0x2A / 255.0, alpha: 1.0)
    )

    static let brandBadgeDivider = dynamic(
        dark: NSColor.white.withAlphaComponent(0.16),
        light: NSColor.black.withAlphaComponent(0.14)
    )

    static let primaryIcon = dynamic(
        dark: NSColor(srgbRed: 0xD6 / 255.0, green: 0xD8 / 255.0, blue: 0xE0 / 255.0, alpha: 1.0),
        light: NSColor(srgbRed: 0x3C / 255.0, green: 0x40 / 255.0, blue: 0x43 / 255.0, alpha: 1.0)
    )

    static let disabledIcon = dynamic(
        dark: NSColor(srgbRed: 0x62 / 255.0, green: 0x65 / 255.0, blue: 0x70 / 255.0, alpha: 1.0),
        light: NSColor(srgbRed: 0xB0 / 255.0, green: 0xB4 / 255.0, blue: 0xBC / 255.0, alpha: 1.0)
    )

    static let secondaryIcon = dynamic(
        dark: NSColor(srgbRed: 0xA6 / 255.0, green: 0xAA / 255.0, blue: 0xB6 / 255.0, alpha: 1.0),
        light: NSColor(srgbRed: 0x5F / 255.0, green: 0x63 / 255.0, blue: 0x68 / 255.0, alpha: 1.0)
    )

    static let newTabSearchIcon = dynamic(
        dark: NSColor(srgbRed: 0x95 / 255.0, green: 0xA2 / 255.0, blue: 0xFF / 255.0, alpha: 0.92),
        light: NSColor(srgbRed: 0x5B / 255.0, green: 0x65 / 255.0, blue: 0xD6 / 255.0, alpha: 1.0)
    )

    static let secureLock = dynamic(
        dark: NSColor(srgbRed: 0x58 / 255.0, green: 0xCE / 255.0, blue: 0x86 / 255.0, alpha: 1.0),
        light: NSColor.systemGreen
    )

    static let iconHoverBackground = dynamic(
        dark: NSColor.white.withAlphaComponent(0.10),
        light: NSColor.black.withAlphaComponent(0.06)
    )

    static let activeToggleBackground = dynamic(
        dark: NSColor(srgbRed: 0.451, green: 0.478, blue: 0.871, alpha: 0.24),
        light: NSColor(srgbRed: 0.451, green: 0.478, blue: 0.871, alpha: 0.16)
    )

    static let shieldsNeutralTint = dynamic(
        dark: NSColor(srgbRed: 0xD4 / 255.0, green: 0xD7 / 255.0, blue: 0xE0 / 255.0, alpha: 1.0),
        light: NSColor(srgbRed: 0xFB / 255.0, green: 0x54 / 255.0, blue: 0x2B / 255.0, alpha: 1.0)
    )

    static let shieldsAggressiveTint = dynamic(
        dark: NSColor(srgbRed: 0x95 / 255.0, green: 0xA2 / 255.0, blue: 0xFF / 255.0, alpha: 1.0),
        light: NSColor.systemPurple
    )

    static let shieldsPausedTint = dynamic(
        dark: NSColor(srgbRed: 0x7A / 255.0, green: 0x7E / 255.0, blue: 0x8A / 255.0, alpha: 1.0),
        light: NSColor.secondaryLabelColor
    )

    static let shieldsCountText = dynamic(
        dark: NSColor(srgbRed: 0xF0 / 255.0, green: 0xF2 / 255.0, blue: 0xF5 / 255.0, alpha: 1.0),
        light: NSColor(srgbRed: 0x22 / 255.0, green: 0x24 / 255.0, blue: 0x2A / 255.0, alpha: 1.0)
    )

    static let shieldsCountBadgeBackground = dynamic(
        dark: NSColor.white.withAlphaComponent(0.08),
        light: NSColor.black.withAlphaComponent(0.06)
    )
}

// MARK: - Toolbar Icon Button with Subtle Brave Hover Pill

@MainActor
private final class ToolbarChromeIconButton: NSButton {
    private var trackingArea: NSTrackingArea?
    private var isHovered = false

    var isHighlightedActive = false
    var customTintColor: NSColor?
    var contextMenuProvider: (() -> NSMenu?)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 6
        isBordered = false
        title = ""
        imagePosition = .imageOnly
        translatesAutoresizingMaskIntoConstraints = false
    }

    override var alignmentRectInsets: NSEdgeInsets {
        NSEdgeInsetsZero
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    func refreshAppearanceColors() {
        if !isEnabled {
            contentTintColor = ToolbarPalette.disabledIcon
        } else if let customTintColor {
            contentTintColor = customTintColor
        } else if isHighlightedActive {
            contentTintColor = ToolbarPalette.bookmarkedTint
        } else {
            contentTintColor = ToolbarPalette.primaryIcon
        }

        effectiveAppearance.performAsCurrentDrawingAppearance {
            if !self.isEnabled {
                self.layer?.backgroundColor = NSColor.clear.cgColor
            } else if self.isHighlightedActive {
                self.layer?.backgroundColor = ToolbarPalette.activeToggleBackground.cgColor
            } else if self.isHovered {
                self.layer?.backgroundColor = ToolbarPalette.iconHoverBackground.cgColor
            } else {
                self.layer?.backgroundColor = NSColor.clear.cgColor
            }
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshAppearanceColors()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingArea {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        refreshAppearanceColors()
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        refreshAppearanceColors()
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        if let provided = contextMenuProvider?() {
            return provided
        }
        return super.menu(for: event)
    }

    override func rightMouseDown(with event: NSEvent) {
        if let provided = contextMenuProvider?() {
            NSMenu.popUpContextMenu(provided, with: event, for: self)
            return
        }
        super.rightMouseDown(with: event)
    }

    override func mouseDown(with event: NSEvent) {
        if event.modifierFlags.contains(.control), let provided = contextMenuProvider?() {
            NSMenu.popUpContextMenu(provided, with: event, for: self)
            return
        }
        super.mouseDown(with: event)
    }
}

/// Pinned Chrome extension icon button (`26×26`, `16×16` real PNG icon) placed left of `extensionsButton`.
@MainActor
private final class ToolbarPinnedExtensionButton: NSButton {
    private let iconImageView = NSImageView()
    private var trackingArea: NSTrackingArea?
    private var isHovered = false
    private let usesFallbackSymbol: Bool

    var onLeftClick: (() -> Void)?
    var contextMenuProvider: (() -> NSMenu?)?

    init(record: ChromeExtensionRecord) {
        let loadedIcon: NSImage? = record.iconPath.flatMap { NSImage(contentsOfFile: $0) }
        self.usesFallbackSymbol = (loadedIcon == nil)
        super.init(frame: NSRect(x: 0, y: 0, width: 26, height: 26))
        wantsLayer = true
        layer?.cornerRadius = 6
        isBordered = false
        title = ""
        toolTip = record.name
        translatesAutoresizingMaskIntoConstraints = false
        target = self
        action = #selector(handleClicked)

        iconImageView.imageScaling = .scaleProportionallyDown
        iconImageView.translatesAutoresizingMaskIntoConstraints = false
        if let loadedIcon {
            loadedIcon.size = NSSize(width: 16, height: 16)
            iconImageView.image = loadedIcon
        } else {
            iconImageView.image = NSImage(
                systemSymbolName: "puzzlepiece.extension",
                accessibilityDescription: record.name
            )?.withSymbolConfiguration(.init(pointSize: 12.5, weight: .medium))
        }

        addSubview(iconImageView)
        NSLayoutConstraint.activate([
            iconImageView.centerXAnchor.constraint(equalTo: centerXAnchor),
            iconImageView.centerYAnchor.constraint(equalTo: centerYAnchor),
            iconImageView.widthAnchor.constraint(equalToConstant: 16),
            iconImageView.heightAnchor.constraint(equalToConstant: 16),
        ])
        refreshAppearanceColors()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    func refreshAppearanceColors() {
        if usesFallbackSymbol {
            iconImageView.contentTintColor = ToolbarPalette.primaryIcon
        }
        effectiveAppearance.performAsCurrentDrawingAppearance {
            self.layer?.backgroundColor = self.isHovered
                ? ToolbarPalette.iconHoverBackground.cgColor
                : NSColor.clear.cgColor
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshAppearanceColors()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingArea {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        refreshAppearanceColors()
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        refreshAppearanceColors()
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        contextMenuProvider?() ?? super.menu(for: event)
    }

    override func rightMouseDown(with event: NSEvent) {
        if let menu = contextMenuProvider?() {
            NSMenu.popUpContextMenu(menu, with: event, for: self)
            return
        }
        super.rightMouseDown(with: event)
    }

    override func mouseDown(with event: NSEvent) {
        if event.modifierFlags.contains(.control), let menu = contextMenuProvider?() {
            NSMenu.popUpContextMenu(menu, with: event, for: self)
            return
        }
        super.mouseDown(with: event)
    }

    @objc private func handleClicked() {
        onLeftClick?()
    }
}

/// Circular Brave-style profile avatar button displayed on the right side of the unified toolbar.
@MainActor
private final class ToolbarProfileAvatarButton: NSButton {
    private var trackingArea: NSTrackingArea?
    private var isHovered = false
    private var accentColorHex: UInt32 = BrowserPreferencesStore.defaultProfileAccentColorHex
    private var isGuest = false
    private var initialText = "個"

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        isBordered = false
        layer?.cornerRadius = 12
        layer?.masksToBounds = true
        translatesAutoresizingMaskIntoConstraints = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    func configure(name: String, initial: String, accentColorHex: UInt32, isGuest: Bool) {
        self.accentColorHex = accentColorHex
        self.isGuest = isGuest
        let trimmedInitial = initial.trimmingCharacters(in: .whitespacesAndNewlines)
        self.initialText = trimmedInitial.isEmpty ? "個" : String(trimmedInitial.prefix(1))
        self.toolTip = isGuest ? "訪客設定檔" : "設定檔：\(name)"
        refreshAppearanceColors()
    }

    func refreshAppearanceColors() {
        let r = CGFloat((accentColorHex >> 16) & 0xFF) / 255.0
        let g = CGFloat((accentColorHex >> 8) & 0xFF) / 255.0
        let b = CGFloat(accentColorHex & 0xFF) / 255.0
        let fillColor = isGuest
            ? NSColor(srgbRed: 0x6B / 255.0, green: 0x72 / 255.0, blue: 0x80 / 255.0, alpha: 1.0)
            : NSColor(srgbRed: r, green: g, blue: b, alpha: 1.0)

        if isGuest {
            attributedTitle = NSAttributedString(string: "")
            title = ""
            image = NSImage(systemSymbolName: "person.fill", accessibilityDescription: "訪客")?
                .withSymbolConfiguration(.init(pointSize: 11, weight: .semibold))
            contentTintColor = .white
        } else {
            image = nil
            attributedTitle = NSAttributedString(
                string: initialText,
                attributes: [
                    .font: NSFont.systemFont(ofSize: 11.5, weight: .semibold),
                    .foregroundColor: NSColor.white,
                ]
            )
        }

        effectiveAppearance.performAsCurrentDrawingAppearance {
            self.layer?.backgroundColor = fillColor.cgColor
            self.layer?.borderWidth = self.isHovered ? 1.5 : 0.75
            self.layer?.borderColor = self.isHovered
                ? NSColor.white.withAlphaComponent(0.75).cgColor
                : NSColor.white.withAlphaComponent(0.22).cgColor
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshAppearanceColors()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingArea {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        refreshAppearanceColors()
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        refreshAppearanceColors()
    }
}

@MainActor
private final class AddressContainerView: NSView {
    weak var ignoredControl: NSView?
    var onEmptyAreaClicked: (() -> Void)?

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if let ignoredControl, !ignoredControl.isHidden, ignoredControl.frame.contains(point) {
            super.mouseDown(with: event)
            return
        }
        onEmptyAreaClicked?()
    }
}

@MainActor
private final class AddressBarTextField: NSTextField {
    var onEscapePressed: (() -> Void)?
    var onFocusChanged: ((Bool) -> Void)?

    override func becomeFirstResponder() -> Bool {
        let became = super.becomeFirstResponder()
        if became {
            onFocusChanged?(true)
        }
        return became
    }

    override func textDidEndEditing(_ notification: Notification) {
        super.textDidEndEditing(notification)
        onFocusChanged?(false)
    }

    override func cancelOperation(_ sender: Any?) {
        onEscapePressed?()
        super.cancelOperation(sender)
    }
}

// MARK: - Native Non-Activating Omnibox Suggestions Dropdown

@MainActor
private final class OmniboxSuggestionsPanel: NSPanel {
    init(contentRect: NSRect) {
        super.init(
            contentRect: contentRect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        isReleasedWhenClosed = false
        isFloatingPanel = true
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        hidesOnDeactivate = true
        collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary, .transient]
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

@MainActor
private final class OmniboxSuggestionsDropdownController {
    var onSelectSuggestion: ((OmniboxSuggestionItem) -> Void)?
    private(set) var isShown: Bool = false

    private var panel: OmniboxSuggestionsPanel?
    private var containerView: NSView?
    private var stackView: NSStackView?
    private weak var parentWindow: NSWindow?
    private var items: [OmniboxSuggestionItem] = []
    private var selectedIndex: Int?
    private var rowButtons: [OmniboxSuggestionRowButton] = []
    private var lastIsDark: Bool?
    private var lastRenderedFrame: NSRect = .zero

    var selectedSuggestion: OmniboxSuggestionItem? {
        guard let idx = selectedIndex, items.indices.contains(idx) else { return nil }
        return items[idx]
    }

    func present(items: [OmniboxSuggestionItem], anchoredTo anchorView: NSView) {
        guard !items.isEmpty, let hostWindow = anchorView.window else {
            close()
            return
        }

        let rowHeight: CGFloat = 38
        let verticalPadding: CGFloat = 6
        let panelWidth = max(280, anchorView.bounds.width)
        let panelHeight = CGFloat(items.count) * rowHeight + verticalPadding * 2

        let anchorInWindow = anchorView.convert(anchorView.bounds, to: nil)
        let anchorInScreen = hostWindow.convertToScreen(anchorInWindow)
        let frame = NSRect(
            x: floor(anchorInScreen.minX),
            y: floor(anchorInScreen.minY - 4 - panelHeight),
            width: floor(panelWidth),
            height: floor(panelHeight)
        )

        let isDark = hostWindow.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua

        // Zero-work fast-path when identical suggestions, theme, and geometry are already shown.
        if isShown,
           self.items == items,
           lastIsDark == isDark,
           lastRenderedFrame == frame,
           parentWindow === hostWindow
        {
            return
        }

        self.items = items
        self.selectedIndex = nil

        let targetPanel: OmniboxSuggestionsPanel
        let container: NSView
        let stack: NSStackView
        if let existingPanel = panel, let existingContainer = containerView, let existingStack = stackView {
            targetPanel = existingPanel
            container = existingContainer
            stack = existingStack
        } else {
            let createdPanel = OmniboxSuggestionsPanel(contentRect: frame)
            let createdContainer = NSView(frame: NSRect(origin: .zero, size: frame.size))
            createdContainer.wantsLayer = true
            createdContainer.layer?.cornerRadius = 10
            createdContainer.layer?.masksToBounds = true
            createdContainer.layer?.borderWidth = 1

            let createdStack = NSStackView()
            createdStack.orientation = .vertical
            createdStack.alignment = .leading
            createdStack.spacing = 0
            createdStack.detachesHiddenViews = true
            createdStack.translatesAutoresizingMaskIntoConstraints = false
            createdContainer.addSubview(createdStack)
            NSLayoutConstraint.activate([
                createdStack.leadingAnchor.constraint(equalTo: createdContainer.leadingAnchor, constant: 4),
                createdStack.trailingAnchor.constraint(equalTo: createdContainer.trailingAnchor, constant: -4),
                createdStack.topAnchor.constraint(equalTo: createdContainer.topAnchor, constant: verticalPadding),
                createdStack.bottomAnchor.constraint(equalTo: createdContainer.bottomAnchor, constant: -verticalPadding),
            ])

            createdPanel.contentView = createdContainer
            panel = createdPanel
            containerView = createdContainer
            stackView = createdStack
            targetPanel = createdPanel
            container = createdContainer
            stack = createdStack
        }

        if lastIsDark != isDark {
            targetPanel.appearance = hostWindow.effectiveAppearance
            container.layer?.backgroundColor = (isDark
                ? NSColor(srgbRed: 0x1E / 255.0, green: 0x1F / 255.0, blue: 0x26 / 255.0, alpha: 1.0)
                : NSColor.white).cgColor
            container.layer?.borderColor = (isDark
                ? NSColor.white.withAlphaComponent(0.12)
                : NSColor.black.withAlphaComponent(0.10)).cgColor
            lastIsDark = isDark
        }

        // Reuse existing row views in-place to eliminate per-keystroke view allocation & AutoLayout churn.
        while rowButtons.count < items.count {
            let row = OmniboxSuggestionRowButton(item: items[rowButtons.count], isDark: isDark)
            stack.addArrangedSubview(row)
            NSLayoutConstraint.activate([
                row.widthAnchor.constraint(equalTo: stack.widthAnchor),
                row.heightAnchor.constraint(equalToConstant: rowHeight),
            ])
            rowButtons.append(row)
        }

        for (idx, row) in rowButtons.enumerated() {
            if idx < items.count {
                let item = items[idx]
                row.isHidden = false
                row.update(item: item, isDark: isDark, highlighted: idx == selectedIndex)
                row.onClick = { [weak self] in
                    self?.onSelectSuggestion?(item)
                }
            } else {
                row.isHidden = true
                row.onClick = nil
            }
        }

        if parentWindow !== hostWindow {
            parentWindow?.removeChildWindow(targetPanel)
            hostWindow.addChildWindow(targetPanel, ordered: .above)
            parentWindow = hostWindow
        }
        if lastRenderedFrame != frame {
            targetPanel.setFrame(frame, display: !isShown)
            lastRenderedFrame = frame
        }
        if !isShown {
            targetPanel.orderFront(nil)
            isShown = true
        }
    }

    func moveSelection(delta: Int) {
        guard !items.isEmpty else { return }
        if let current = selectedIndex {
            let next = (current + delta + items.count) % items.count
            selectedIndex = next
        } else {
            selectedIndex = delta >= 0 ? 0 : (items.count - 1)
        }
        for idx in 0..<items.count where idx < rowButtons.count {
            rowButtons[idx].setHighlighted(idx == selectedIndex)
        }
    }

    func close() {
        if let panel, isShown {
            parentWindow?.removeChildWindow(panel)
            panel.orderOut(nil)
        }
        for row in rowButtons {
            row.onClick = nil
        }
        self.parentWindow = nil
        self.items = []
        self.selectedIndex = nil
        self.lastRenderedFrame = .zero
        self.isShown = false
    }
}

@MainActor
private final class OmniboxSuggestionRowButton: NSButton {
    var onClick: (() -> Void)?
    private var isDark: Bool
    private var isSelectedRow = false
    private var currentKind: OmniboxSuggestionKind?
    private let iconView = NSImageView()
    private let titleField = NSTextField(labelWithString: "")
    private let subtitleField = NSTextField(labelWithString: "")

    init(item: OmniboxSuggestionItem, isDark: Bool) {
        self.isDark = isDark
        super.init(frame: .zero)
        isBordered = false
        wantsLayer = true
        layer?.cornerRadius = 6
        title = ""
        translatesAutoresizingMaskIntoConstraints = false
        target = self
        action = #selector(handleClick)

        iconView.translatesAutoresizingMaskIntoConstraints = false

        titleField.font = .systemFont(ofSize: 12.5, weight: .medium)
        titleField.lineBreakMode = .byTruncatingTail
        titleField.translatesAutoresizingMaskIntoConstraints = false

        subtitleField.font = .systemFont(ofSize: 11)
        subtitleField.lineBreakMode = .byTruncatingTail
        subtitleField.translatesAutoresizingMaskIntoConstraints = false

        addSubview(iconView)
        addSubview(titleField)
        addSubview(subtitleField)

        NSLayoutConstraint.activate([
            iconView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            iconView.centerYAnchor.constraint(equalTo: centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: 15),
            iconView.heightAnchor.constraint(equalToConstant: 15),

            titleField.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 8),
            titleField.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            titleField.topAnchor.constraint(equalTo: topAnchor, constant: 4),

            subtitleField.leadingAnchor.constraint(equalTo: titleField.leadingAnchor),
            subtitleField.trailingAnchor.constraint(equalTo: titleField.trailingAnchor),
            subtitleField.topAnchor.constraint(equalTo: titleField.bottomAnchor, constant: 1),
        ])

        applyThemeColors(isDark: isDark)
        update(item: item, isDark: isDark, highlighted: false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    func update(item: OmniboxSuggestionItem, isDark: Bool, highlighted: Bool) {
        let themeChanged = (self.isDark != isDark)
        if themeChanged {
            self.isDark = isDark
            applyThemeColors(isDark: isDark)
        }
        if currentKind != item.kind {
            currentKind = item.kind
            let symbolName: String
            switch item.kind {
            case .openTab: symbolName = "macwindow"
            case .bookmark: symbolName = "bookmark.fill"
            case .history: symbolName = "clock"
            case .search: symbolName = "magnifyingglass"
            }
            iconView.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: item.title)?
                .withSymbolConfiguration(.init(pointSize: 11.5, weight: .medium))
        }
        if titleField.stringValue != item.title {
            titleField.stringValue = item.title
        }
        if subtitleField.stringValue != item.subtitle {
            subtitleField.stringValue = item.subtitle
        }
        if isSelectedRow != highlighted || themeChanged {
            setHighlighted(highlighted)
        }
    }

    private func applyThemeColors(isDark: Bool) {
        iconView.contentTintColor = isDark
            ? NSColor(srgbRed: 0x9C / 255.0, green: 0xA2 / 255.0, blue: 0xB2 / 255.0, alpha: 1.0)
            : NSColor(srgbRed: 0x5E / 255.0, green: 0x64 / 255.0, blue: 0x70 / 255.0, alpha: 1.0)
        titleField.textColor = isDark
            ? NSColor(srgbRed: 0xEE / 255.0, green: 0xF0 / 255.0, blue: 0xF5 / 255.0, alpha: 1.0)
            : NSColor(srgbRed: 0x1C / 255.0, green: 0x1E / 255.0, blue: 0x24 / 255.0, alpha: 1.0)
        subtitleField.textColor = isDark
            ? NSColor(srgbRed: 0x8F / 255.0, green: 0x95 / 255.0, blue: 0xA5 / 255.0, alpha: 1.0)
            : NSColor(srgbRed: 0x62 / 255.0, green: 0x67 / 255.0, blue: 0x73 / 255.0, alpha: 1.0)
    }

    func setHighlighted(_ highlighted: Bool) {
        isSelectedRow = highlighted
        layer?.backgroundColor = highlighted
            ? (isDark
                ? NSColor(srgbRed: 0x45 / 255.0, green: 0x49 / 255.0, blue: 0x8C / 255.0, alpha: 0.55).cgColor
                : NSColor(srgbRed: 0x5E / 255.0, green: 0x60 / 255.0, blue: 0xE6 / 255.0, alpha: 0.14).cgColor)
            : NSColor.clear.cgColor
    }

    @objc private func handleClick() {
        onClick?()
    }
}
