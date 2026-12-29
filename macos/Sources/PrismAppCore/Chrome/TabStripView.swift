import AppKit

/// Lightweight value snapshot rendered by a single Brave-style card in `TabStripView`
/// and `VerticalTabSidebarView`.
public struct TabStripItemSnapshot: Equatable, Sendable {
    public let id: UUID
    public let title: String
    public let isLoading: Bool
    public let blockedCount: Int
    public let isSelected: Bool
    public let faviconURL: String?
    public let isHibernated: Bool
    public let isPinned: Bool
    public let isAudioMuted: Bool
    public let groupID: UUID?
    public let groupName: String?
    public let groupColor: TabGroupColor?

    public init(
        id: UUID,
        title: String,
        isLoading: Bool,
        blockedCount: Int,
        isSelected: Bool,
        faviconURL: String? = nil,
        isHibernated: Bool = false,
        isPinned: Bool = false,
        isAudioMuted: Bool = false,
        groupID: UUID? = nil,
        groupName: String? = nil,
        groupColor: TabGroupColor? = nil
    ) {
        self.id = id
        self.title = title
        self.isLoading = isLoading
        self.blockedCount = blockedCount
        self.isSelected = isSelected
        self.faviconURL = faviconURL
        self.isHibernated = isHibernated
        self.isPinned = isPinned
        self.isAudioMuted = isAudioMuted
        self.groupID = groupID
        self.groupName = groupName
        self.groupColor = groupColor
    }
}

@MainActor
public protocol TabStripViewDelegate: AnyObject {
    func tabStripView(_ view: TabStripView, didSelectTabWithID id: UUID)
    func tabStripView(_ view: TabStripView, didCloseTabWithID id: UUID)
    func tabStripViewDidRequestNewTab(_ view: TabStripView)
    func tabStripView(_ view: TabStripView, didMoveTabFrom sourceIndex: Int, to destinationIndex: Int)
    func tabStripView(_ view: TabStripView, didClickTabSearchButton anchorView: NSView)
    func tabStripViewDidDoubleClickEmptySpace(_ view: TabStripView)
    func tabStripView(_ view: TabStripView, contextMenuForTabWithID id: UUID) -> NSMenu?
    func tabStripView(_ view: TabStripView, didToggleMuteForTabWithID id: UUID)
}

public extension TabStripViewDelegate {
    func tabStripView(_ view: TabStripView, didMoveTabFrom sourceIndex: Int, to destinationIndex: Int) {}
    func tabStripView(_ view: TabStripView, didClickTabSearchButton anchorView: NSView) {}
    func tabStripViewDidDoubleClickEmptySpace(_ view: TabStripView) {}
    func tabStripView(_ view: TabStripView, contextMenuForTabWithID id: UUID) -> NSMenu? { nil }
    func tabStripView(_ view: TabStripView, didToggleMuteForTabWithID id: UUID) {}
}

/// Brave-style top-row native AppKit tab strip (Layer 1, inline with macOS traffic lights).
///
/// Features:
/// - Reserves `78pt` leading space for native macOS red/yellow/green window buttons.
/// - Brave-style floating rounded tab cards (`30pt` tall with `4pt` vertical breathing room, `8pt` corner radius).
/// - Subtle `1pt × 16pt` vertical dividers between inactive tabs (automatically hidden on both sides of the active or hovered tab).
/// - Smart fallback icons (`gearshape` for Settings, `shield.lefthalf.filled` for New Tab, `globe` + async `FaviconCache` for web pages).
/// - Clean close button (`×`): shown only when the tab is active or hovered.
/// - `+` button anchored beside the trailing tab and a trailing Brave Tab Search chevron (`⌄`) button.
/// - Dynamic smooth width compression from `220pt` down to `56pt`, transitioning cleanly into horizontal scrolling.
/// - Drag-to-reorder (`mouseDragged` -> `didMoveTabFrom:to:`) and middle-click to close (`otherMouseUp` button 2).
@MainActor
public final class TabStripView: NSView {
    public static let stripHeight: CGFloat = 38
    public static let trafficLightLeadingInset: CGFloat = 78
    public static let pinnedTabWidth: CGFloat = 38
    public static let maxTabWidth: CGFloat = 220
    public static let minTabWidth: CGFloat = 56
    public static let tabSpacing: CGFloat = 4
    private static let trailingPadding: CGFloat = 10
    private static let newTabButtonWidth: CGFloat = 26
    private static let newTabButtonGap: CGFloat = 4
    private static let tabSearchButtonSize: CGFloat = 24
    private static let tabSearchButtonGap: CGFloat = 8
    private static let fallbackLayoutWidth: CGFloat = 1280

    public weak var delegate: TabStripViewDelegate?
    public let faviconCache: FaviconCache
    /// Optional closure invoked when the user double-clicks empty titlebar space in the tab strip
    /// and system preference `AppleActionOnDoubleClick` is neither `"Minimize"` nor `"None"`.
    public var onDoubleClickEmptySpace: (() -> Void)?
    /// Optional test hook intercepting window drag dispatch (`performDrag(with:)`) once the 3pt drag threshold is met.
    public var onPerformWindowDragForTesting: ((NSEvent) -> Void)?
    /// Minimum pointer travel (in points) required before empty-space dragging initiates a window move,
    /// protecting human double-clicks with 1–2pt hand jitter from prematurely invoking `performDrag(with:)`.
    public static let windowDragThreshold: CGFloat = 3.0

    private let backgroundEffect = NSVisualEffectView()
    private let surfaceBackdropView = NSView()
    private let scrollView = TabStripScrollView()
    private let stackView = TabStripStackView()
    private let newTabButton = StripChromeIconButton()
    private let tabSearchButton = StripChromeIconButton()
    private var scrollViewWidthConstraint: NSLayoutConstraint?
    private var newTabTrailingToSearchConstraint: NSLayoutConstraint?
    private var newTabTrailingToEdgeConstraint: NSLayoutConstraint?

    private var cardViewsByID: [UUID: TabCardView] = [:]
    private var orderedIDs: [UUID] = []
    private var selectedID: UUID?
    private var pendingWindowDragEvent: NSEvent?

    public var hasPendingWindowDrag: Bool {
        pendingWindowDragEvent != nil
    }

    public private(set) var currentTabWidth: CGFloat = TabStripView.maxTabWidth

    /// Controls visibility of the trailing Brave-style Tab Search (`⌄`) dropdown button.
    /// Hiding the button automatically reclaims its horizontal width for tab cards.
    public var isTabSearchButtonVisible: Bool = true {
        didSet {
            guard isTabSearchButtonVisible != oldValue else { return }
            applyTabSearchButtonVisibility()
        }
    }

    public var renderedTabCount: Int {
        orderedIDs.count
    }

    public var renderedTabOrder: [UUID] {
        orderedIDs
    }

    public var tabSearchAnchorView: NSView {
        tabSearchButton
    }

    public var isHorizontalScrollingRequired: Bool {
        let count = orderedIDs.count
        guard count > 0 else { return false }
        let total = CGFloat(count) * Self.minTabWidth + CGFloat(max(0, count - 1)) * Self.tabSpacing
        return total > availableWidthForTabs()
    }

    public init(frame frameRect: NSRect = .zero, faviconCache: FaviconCache = .shared) {
        self.faviconCache = faviconCache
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
        setAccessibilityIdentifier("prism.tabStrip")

        backgroundEffect.material = .titlebar
        backgroundEffect.blendingMode = .behindWindow
        backgroundEffect.state = .followsWindowActiveState
        backgroundEffect.translatesAutoresizingMaskIntoConstraints = false

        surfaceBackdropView.wantsLayer = true
        surfaceBackdropView.translatesAutoresizingMaskIntoConstraints = false

        scrollView.hasHorizontalScroller = false
        scrollView.hasVerticalScroller = false
        scrollView.verticalScrollElasticity = .none
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.translatesAutoresizingMaskIntoConstraints = false

        stackView.orientation = .horizontal
        stackView.alignment = .centerY
        stackView.distribution = .fill
        stackView.spacing = Self.tabSpacing
        stackView.edgeInsets = NSEdgeInsets(top: 4, left: 0, bottom: 4, right: 0)
        stackView.translatesAutoresizingMaskIntoConstraints = false

        let clipView = TabStripClipView()
        clipView.drawsBackground = false
        clipView.documentView = stackView
        scrollView.contentView = clipView

        newTabButton.configure(
            symbolName: "plus",
            pointSize: 12.5,
            weight: .medium,
            accessibilityDescription: "New Tab",
            toolTip: "新增分頁 (⌘T)",
            target: self,
            action: #selector(handleNewTabClicked)
        )
        newTabButton.setAccessibilityIdentifier("prism.newTabButton")

        tabSearchButton.configure(
            symbolName: "chevron.down",
            pointSize: 11,
            weight: .medium,
            accessibilityDescription: "Search Tabs",
            toolTip: "搜尋分頁",
            target: self,
            action: #selector(handleTabSearchClicked)
        )
        tabSearchButton.setAccessibilityIdentifier("prism.tabSearchButton")

        addSubview(backgroundEffect)
        addSubview(surfaceBackdropView)
        addSubview(scrollView)
        addSubview(newTabButton)
        addSubview(tabSearchButton)

        let widthConstraint = scrollView.widthAnchor.constraint(equalToConstant: Self.maxTabWidth)
        widthConstraint.priority = .defaultHigh
        scrollViewWidthConstraint = widthConstraint

        let trailingToSearch = newTabButton.trailingAnchor.constraint(
            lessThanOrEqualTo: tabSearchButton.leadingAnchor,
            constant: -Self.tabSearchButtonGap
        )
        let trailingToEdge = newTabButton.trailingAnchor.constraint(
            lessThanOrEqualTo: trailingAnchor,
            constant: -Self.trailingPadding
        )
        newTabTrailingToSearchConstraint = trailingToSearch
        newTabTrailingToEdgeConstraint = trailingToEdge

        NSLayoutConstraint.activate([
            backgroundEffect.leadingAnchor.constraint(equalTo: leadingAnchor),
            backgroundEffect.trailingAnchor.constraint(equalTo: trailingAnchor),
            backgroundEffect.topAnchor.constraint(equalTo: topAnchor),
            backgroundEffect.bottomAnchor.constraint(equalTo: bottomAnchor),

            surfaceBackdropView.leadingAnchor.constraint(equalTo: leadingAnchor),
            surfaceBackdropView.trailingAnchor.constraint(equalTo: trailingAnchor),
            surfaceBackdropView.topAnchor.constraint(equalTo: topAnchor),
            surfaceBackdropView.bottomAnchor.constraint(equalTo: bottomAnchor),

            scrollView.leadingAnchor.constraint(
                equalTo: leadingAnchor,
                constant: Self.trafficLightLeadingInset
            ),
            scrollView.topAnchor.constraint(equalTo: topAnchor),
            scrollView.bottomAnchor.constraint(equalTo: bottomAnchor),
            widthConstraint,

            stackView.topAnchor.constraint(equalTo: clipView.topAnchor),
            stackView.bottomAnchor.constraint(equalTo: clipView.bottomAnchor),
            stackView.leadingAnchor.constraint(equalTo: clipView.leadingAnchor),
            stackView.heightAnchor.constraint(equalTo: scrollView.heightAnchor),

            newTabButton.leadingAnchor.constraint(
                equalTo: scrollView.trailingAnchor,
                constant: Self.newTabButtonGap
            ),
            trailingToSearch,
            newTabButton.centerYAnchor.constraint(equalTo: centerYAnchor),
            newTabButton.widthAnchor.constraint(equalToConstant: Self.newTabButtonWidth),
            newTabButton.heightAnchor.constraint(equalToConstant: 24),

            tabSearchButton.trailingAnchor.constraint(
                equalTo: trailingAnchor,
                constant: -Self.trailingPadding
            ),
            tabSearchButton.centerYAnchor.constraint(equalTo: centerYAnchor),
            tabSearchButton.widthAnchor.constraint(equalToConstant: Self.tabSearchButtonSize),
            tabSearchButton.heightAnchor.constraint(equalToConstant: Self.tabSearchButtonSize),
        ])

        applyTabSearchButtonVisibility()
        applyAppearanceColors()
    }

    public override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyAppearanceColors()
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyAppearanceColors()
    }

    public override func layout() {
        super.layout()
        recalculateTabWidths()
    }

    public override var mouseDownCanMoveWindow: Bool {
        false
    }

    public override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }

    public override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHidden, alphaValue > 0 else { return nil }
        let localPoint = convert(point, from: superview)
        guard bounds.contains(localPoint) else { return nil }

        // 1. Check `+` and visible `⌄` buttons with a +2pt forgiving hit zone.
        if !newTabButton.isHidden && newTabButton.frame.insetBy(dx: -2, dy: -2).contains(localPoint) {
            return newTabButton
        }
        if !tabSearchButton.isHidden && tabSearchButton.frame.insetBy(dx: -2, dy: -2).contains(localPoint) {
            return tabSearchButton
        }

        // 2. Across the tab strip scroll region, cover the entire vertical height (0...stripHeight,
        //    including top/bottom 4pt breathing room) and project horizontal hits onto visible tab cards.
        let scrollFrame = scrollView.frame
        if scrollFrame.width > 0,
           localPoint.x >= scrollFrame.minX,
           localPoint.x <= scrollFrame.maxX
        {
            for id in orderedIDs {
                guard let card = cardViewsByID[id], !card.isHidden else { continue }
                let cardFrameInStrip = card.convert(card.bounds, to: self)
                let visibleMinX = max(cardFrameInStrip.minX, scrollFrame.minX)
                let visibleMaxX = min(cardFrameInStrip.maxX, scrollFrame.maxX)
                guard visibleMaxX > visibleMinX else { continue }

                if localPoint.x >= visibleMinX && localPoint.x <= visibleMaxX {
                    let pointInCard = convert(localPoint, to: card)
                    if card.hitsCloseButton(atPointInCard: pointInCard) {
                        return card.closeButtonView
                    }
                    if card.hitsMuteButton(atPointInCard: pointInCard) {
                        return card.muteButtonView
                    }
                    return card
                }
            }
        }

        // 3. Empty titlebar space returns `self` so `mouseDown` drags the window or zooms on double-click.
        return self
    }

    public override func mouseDown(with event: NSEvent) {
        if event.clickCount >= 2 && event.clickCount.isMultiple(of: 2) {
            pendingWindowDragEvent = nil
            handleEmptySpaceDoubleClick()
            return
        }
        // Defer `performDrag(with:)` until pointer movement meets `windowDragThreshold` (3.0pt)
        // so double-clicks with minor hand jitter are never swallowed by a synchronous drag loop.
        pendingWindowDragEvent = event
    }

    public override func mouseDragged(with event: NSEvent) {
        guard let downEvent = pendingWindowDragEvent else { return }
        let dx = event.locationInWindow.x - downEvent.locationInWindow.x
        let dy = event.locationInWindow.y - downEvent.locationInWindow.y
        guard hypot(dx, dy) >= Self.windowDragThreshold else { return }
        pendingWindowDragEvent = nil
        if let onPerformWindowDragForTesting {
            onPerformWindowDragForTesting(downEvent)
        } else {
            window?.performDrag(with: downEvent)
        }
    }

    public override func mouseUp(with event: NSEvent) {
        pendingWindowDragEvent = nil
    }

    /// Handles double-clicking empty space in the tab strip according to macOS `AppleActionOnDoubleClick`:
    /// does nothing when `"None"`, minimizes when `"Minimize"`, and otherwise zooms the window to 100%
    /// of the active screen's visible frame (or restores its prior frame if already zoomed).
    public func handleEmptySpaceDoubleClick(appleActionOverride: String? = nil) {
        let action = appleActionOverride
            ?? UserDefaults.standard.string(forKey: "AppleActionOnDoubleClick")
        if action?.caseInsensitiveCompare("None") == .orderedSame {
            return
        }
        if action?.caseInsensitiveCompare("Minimize") == .orderedSame {
            window?.performMiniaturize(nil)
            return
        }
        if let onDoubleClickEmptySpace {
            onDoubleClickEmptySpace()
        } else if let delegate {
            delegate.tabStripViewDidDoubleClickEmptySpace(self)
        } else {
            window?.performZoom(nil)
        }
    }

    public func syncTabs(_ snapshots: [TabStripItemSnapshot], animated: Bool = false) {
        let incomingIDs = snapshots.map(\.id)
        let incomingSet = Set(incomingIDs)

        for existingID in orderedIDs where !incomingSet.contains(existingID) {
            if let card = cardViewsByID.removeValue(forKey: existingID) {
                stackView.removeArrangedSubview(card)
                card.removeFromSuperview()
            }
        }

        var newSelectedID: UUID?
        for (index, snapshot) in snapshots.enumerated() {
            if snapshot.isSelected {
                newSelectedID = snapshot.id
            }

            if let card = cardViewsByID[snapshot.id] {
                card.apply(snapshot, animated: animated)
                if stackView.arrangedSubviews.indices.contains(index),
                   stackView.arrangedSubviews[index] !== card {
                    stackView.removeArrangedSubview(card)
                    stackView.insertArrangedSubview(card, at: index)
                }
            } else {
                let card = TabCardView(tabID: snapshot.id, faviconCache: faviconCache)
                card.onSelect = { [weak self] id in
                    guard let self else { return }
                    self.delegate?.tabStripView(self, didSelectTabWithID: id)
                }
                card.onClose = { [weak self] id in
                    guard let self else { return }
                    self.delegate?.tabStripView(self, didCloseTabWithID: id)
                }
                card.onToggleMute = { [weak self] id in
                    guard let self else { return }
                    self.delegate?.tabStripView(self, didToggleMuteForTabWithID: id)
                }
                card.onContextMenuRequested = { [weak self] id in
                    guard let self else { return nil }
                    return self.delegate?.tabStripView(self, contextMenuForTabWithID: id)
                }
                card.onMiddleClick = { [weak self] id in
                    self?.handleMiddleClick(onTabID: id)
                }
                card.onDragMoved = { [weak self] id, pointInWindow in
                    self?.handleCardDragMoved(tabID: id, pointInWindow: pointInWindow)
                }
                card.onHoverChanged = { [weak self] _ in
                    self?.refreshTabDividers()
                }
                card.apply(snapshot, animated: false)
                cardViewsByID[snapshot.id] = card
                if index <= stackView.arrangedSubviews.count {
                    stackView.insertArrangedSubview(card, at: index)
                } else {
                    stackView.addArrangedSubview(card)
                }
            }
        }

        orderedIDs = incomingIDs
        let selectionChanged = selectedID != newSelectedID
        selectedID = newSelectedID

        refreshTabDividers()
        recalculateTabWidths()

        if selectionChanged, let activeID = newSelectedID, let activeCard = cardViewsByID[activeID] {
            stackView.layoutSubtreeIfNeeded()
            activeCard.scrollToVisible(activeCard.bounds)
        }
    }

    /// O(1) single-tab metadata update without touching sibling tabs.
    public func updateTab(_ snapshot: TabStripItemSnapshot, animated: Bool = false) {
        let previousPinned = cardViewsByID[snapshot.id]?.isPinnedCard ?? false
        if snapshot.isSelected {
            selectedID = snapshot.id
        } else if selectedID == snapshot.id {
            selectedID = nil
        }
        cardViewsByID[snapshot.id]?.apply(snapshot, animated: animated)
        if previousPinned != snapshot.isPinned {
            recalculateTabWidths()
        }
        refreshTabDividers()
    }

    /// Testable entry point returning the native right-click context menu for `id`.
    public func contextMenuForTab(id: UUID) -> NSMenu? {
        delegate?.tabStripView(self, contextMenuForTabWithID: id)
    }

    /// Testable entry point for middle-clicking a tab card (buttonNumber == 2) to close it.
    public func handleMiddleClick(onTabID id: UUID) {
        guard cardViewsByID[id] != nil else { return }
        delegate?.tabStripView(self, didCloseTabWithID: id)
    }

    /// Directly testable drag-reorder helper mirroring interactive `mouseDragged` behavior.
    @discardableResult
    public func simulateDragTab(from sourceIndex: Int, to destinationIndex: Int) -> Bool {
        moveCard(from: sourceIndex, to: destinationIndex)
    }

    /// Testable entry point for clicking the trailing Tab Search (`⌄`) button.
    public func simulateTabSearchClick() {
        handleTabSearchClicked()
    }

    /// Test helper inspecting whether the close button (`×`) is currently hidden on a given tab card.
    public func isCloseButtonHidden(forTabID id: UUID) -> Bool? {
        cardViewsByID[id]?.isCloseButtonHidden
    }

    /// Test helper simulating pointer hover enter/exit on a given tab card.
    public func simulateHover(_ hovered: Bool, onTabID id: UUID) {
        cardViewsByID[id]?.setHovered(hovered)
        refreshTabDividers()
    }

    /// Test helper returning the currently displayed favicon URL on a tab card.
    public func displayedFaviconURL(forTabID id: UUID) -> String? {
        cardViewsByID[id]?.displayedFaviconURL
    }

    /// Test helper returning the underlying card view for a tab ID (for `hitTest` verification).
    public func tabCardViewForTesting(tabID: UUID) -> NSView? {
        cardViewsByID[tabID]
    }

    /// Test helper returning a tab card's frame in `TabStripView` bounds coordinates.
    public func tabFrameInStrip(forTabID id: UUID) -> CGRect? {
        guard let card = cardViewsByID[id] else { return nil }
        layoutSubtreeIfNeeded()
        return card.convert(card.bounds, to: self)
    }

    /// Computes dynamic tab width for the current strip width (`38pt` pinned, `220pt` down to `56pt` regular).
    public func recalculateTabWidths() {
        let count = orderedIDs.count
        let available = availableWidthForTabs()

        guard count > 0 else {
            currentTabWidth = Self.maxTabWidth
            if scrollViewWidthConstraint?.constant != 0 {
                scrollViewWidthConstraint?.constant = 0
            }
            return
        }

        let pinnedCount = orderedIDs.reduce(into: 0) { acc, id in
            if cardViewsByID[id]?.isPinnedCard == true { acc += 1 }
        }
        let regularCount = count - pinnedCount
        let totalSpacing = CGFloat(max(0, count - 1)) * Self.tabSpacing
        let pinnedTotalWidth = CGFloat(pinnedCount) * Self.pinnedTabWidth

        let targetWidth: CGFloat
        if regularCount > 0 {
            let remainingForRegular = max(Self.minTabWidth, available - totalSpacing - pinnedTotalWidth)
            let rawWidth = remainingForRegular / CGFloat(regularCount)
            targetWidth = min(Self.maxTabWidth, max(Self.minTabWidth, floor(rawWidth)))
        } else {
            targetWidth = Self.maxTabWidth
        }
        currentTabWidth = targetWidth

        for id in orderedIDs {
            guard let card = cardViewsByID[id] else { continue }
            card.updateTargetWidth(card.isPinnedCard ? Self.pinnedTabWidth : targetWidth)
        }

        let contentWidth = pinnedTotalWidth + CGFloat(regularCount) * targetWidth + totalSpacing
        let clampedScrollWidth = min(available, contentWidth)
        if scrollViewWidthConstraint?.constant != clampedScrollWidth {
            scrollViewWidthConstraint?.constant = clampedScrollWidth
        }
    }

    private func applyTabSearchButtonVisibility() {
        tabSearchButton.isHidden = !isTabSearchButtonVisible
        newTabTrailingToSearchConstraint?.isActive = isTabSearchButtonVisible
        newTabTrailingToEdgeConstraint?.isActive = !isTabSearchButtonVisible
        recalculateTabWidths()
        needsLayout = true
    }

    private func applyAppearanceColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            self.surfaceBackdropView.layer?.backgroundColor = TabStripPalette.stripBackground.cgColor
        }
        newTabButton.refreshAppearanceColors()
        tabSearchButton.refreshAppearanceColors()
        for card in cardViewsByID.values {
            card.refreshAppearanceColors()
        }
    }

    /// Hides the right vertical divider for any card that is active/hovered,
    /// or immediately precedes an active/hovered card (matching Brave macOS).
    private func refreshTabDividers() {
        for (index, id) in orderedIDs.enumerated() {
            guard let card = cardViewsByID[id] else { continue }
            let isNextEmphasized: Bool
            if index + 1 < orderedIDs.count, let nextCard = cardViewsByID[orderedIDs[index + 1]] {
                isNextEmphasized = nextCard.isSelectedOrHovered
            } else {
                isNextEmphasized = false
            }
            card.setTrailingDividerSuppressed(card.isSelectedOrHovered || isNextEmphasized)
        }
    }

    private func availableWidthForTabs() -> CGFloat {
        let referenceWidth = bounds.width > 0 ? bounds.width : Self.fallbackLayoutWidth
        var reservedRight = Self.newTabButtonGap + Self.newTabButtonWidth + Self.trailingPadding
        if isTabSearchButtonVisible {
            reservedRight += Self.tabSearchButtonGap + Self.tabSearchButtonSize
        }
        return max(Self.minTabWidth, referenceWidth - Self.trafficLightLeadingInset - reservedRight)
    }

    private func handleCardDragMoved(tabID: UUID, pointInWindow: NSPoint) {
        guard let sourceIndex = orderedIDs.firstIndex(of: tabID), orderedIDs.count > 1 else {
            return
        }
        let localPoint = stackView.convert(pointInWindow, from: nil)
        let stride = max(1, currentTabWidth + Self.tabSpacing)
        let rawIndex = Int(floor(localPoint.x / stride))
        let targetIndex = min(max(rawIndex, 0), orderedIDs.count - 1)
        guard targetIndex != sourceIndex else { return }
        _ = moveCard(from: sourceIndex, to: targetIndex)
    }

    @discardableResult
    private func moveCard(from sourceIndex: Int, to destinationIndex: Int) -> Bool {
        guard orderedIDs.indices.contains(sourceIndex),
              orderedIDs.indices.contains(destinationIndex),
              sourceIndex != destinationIndex
        else {
            return false
        }

        let movedID = orderedIDs.remove(at: sourceIndex)
        orderedIDs.insert(movedID, at: destinationIndex)

        if let card = cardViewsByID[movedID] {
            stackView.removeArrangedSubview(card)
            stackView.insertArrangedSubview(card, at: destinationIndex)
        }

        refreshTabDividers()
        delegate?.tabStripView(self, didMoveTabFrom: sourceIndex, to: destinationIndex)
        return true
    }

    @objc private func handleNewTabClicked() {
        delegate?.tabStripViewDidRequestNewTab(self)
    }

    @objc private func handleTabSearchClicked() {
        delegate?.tabStripView(self, didClickTabSearchButton: tabSearchButton)
    }
}

// MARK: - Dynamic Brave-Aligned Palette

private enum TabStripPalette {
    private static func dynamic(dark: NSColor, light: NSColor) -> NSColor {
        NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            return isDark ? dark : light
        }
    }

    /// Layer 1 strip background: Dark `#1B1C20`, Light `#DEE1E6`.
    static let stripBackground = dynamic(
        dark: NSColor(srgbRed: 0x1B / 255.0, green: 0x1C / 255.0, blue: 0x20 / 255.0, alpha: 1.0),
        light: NSColor(srgbRed: 0xDE / 255.0, green: 0xE1 / 255.0, blue: 0xE6 / 255.0, alpha: 1.0)
    )

    /// Active floating tab card fill: Dark `#33353C`, Light `#FFFFFF`.
    static let activeCardBackground = dynamic(
        dark: NSColor(srgbRed: 0x33 / 255.0, green: 0x35 / 255.0, blue: 0x3C / 255.0, alpha: 1.0),
        light: NSColor.white
    )

    /// Active floating tab card hairline border: Dark `white 0.08`, Light `black 0.07`.
    static let activeCardBorder = dynamic(
        dark: NSColor.white.withAlphaComponent(0.08),
        light: NSColor.black.withAlphaComponent(0.07)
    )

    /// Inactive hovered tab card fill: Dark `#272930`, Light `#EAECEF`.
    static let hoverCardBackground = dynamic(
        dark: NSColor(srgbRed: 0x27 / 255.0, green: 0x29 / 255.0, blue: 0x30 / 255.0, alpha: 1.0),
        light: NSColor(srgbRed: 0xEA / 255.0, green: 0xEC / 255.0, blue: 0xEF / 255.0, alpha: 1.0)
    )

    /// Vertical divider between inactive tabs: Dark `white 0.14`, Light `black 0.15`.
    static let tabDivider = dynamic(
        dark: NSColor.white.withAlphaComponent(0.14),
        light: NSColor.black.withAlphaComponent(0.15)
    )

    static let activeTitleText = dynamic(
        dark: NSColor(srgbRed: 0xF0 / 255.0, green: 0xF2 / 255.0, blue: 0xF5 / 255.0, alpha: 1.0),
        light: NSColor(srgbRed: 0x1F / 255.0, green: 0x21 / 255.0, blue: 0x26 / 255.0, alpha: 1.0)
    )

    static let inactiveTitleText = dynamic(
        dark: NSColor(srgbRed: 0xB5 / 255.0, green: 0xB8 / 255.0, blue: 0xC2 / 255.0, alpha: 1.0),
        light: NSColor(srgbRed: 0x4B / 255.0, green: 0x4F / 255.0, blue: 0x58 / 255.0, alpha: 1.0)
    )

    static let hibernatedTitleText = dynamic(
        dark: NSColor(srgbRed: 0x80 / 255.0, green: 0x84 / 255.0, blue: 0x91 / 255.0, alpha: 1.0),
        light: NSColor(srgbRed: 0x7A / 255.0, green: 0x7F / 255.0, blue: 0x8A / 255.0, alpha: 1.0)
    )

    static let smartIconTint = dynamic(
        dark: NSColor(srgbRed: 0xCA / 255.0, green: 0xCD / 255.0, blue: 0xD6 / 255.0, alpha: 1.0),
        light: NSColor(srgbRed: 0x4E / 255.0, green: 0x52 / 255.0, blue: 0x5C / 255.0, alpha: 1.0)
    )

    static let globeIconTint = dynamic(
        dark: NSColor(srgbRed: 0xA8 / 255.0, green: 0xAC / 255.0, blue: 0xB8 / 255.0, alpha: 1.0),
        light: NSColor(srgbRed: 0x5F / 255.0, green: 0x63 / 255.0, blue: 0x68 / 255.0, alpha: 1.0)
    )

    static let chromeIconTint = dynamic(
        dark: NSColor(srgbRed: 0xC8 / 255.0, green: 0xCB / 255.0, blue: 0xD4 / 255.0, alpha: 1.0),
        light: NSColor(srgbRed: 0x49 / 255.0, green: 0x4C / 255.0, blue: 0x54 / 255.0, alpha: 1.0)
    )

    static let chromeIconHoverBackground = dynamic(
        dark: NSColor.white.withAlphaComponent(0.10),
        light: NSColor.black.withAlphaComponent(0.07)
    )

    static let closeButtonHoverBackground = dynamic(
        dark: NSColor.white.withAlphaComponent(0.12),
        light: NSColor.black.withAlphaComponent(0.08)
    )
}

// MARK: - Non-Window-Dragging Strip Containers

@MainActor
private final class TabStripScrollView: NSScrollView {
    override var mouseDownCanMoveWindow: Bool { false }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func scrollWheel(with event: NSEvent) {
        if abs(event.scrollingDeltaX) > 0.01 || abs(event.deltaX) > 0.01 {
            super.scrollWheel(with: event)
        }
    }
}

@MainActor
private final class TabStripClipView: NSClipView {
    override var mouseDownCanMoveWindow: Bool { false }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func constrainBoundsRect(_ proposedBounds: NSRect) -> NSRect {
        var constrained = super.constrainBoundsRect(proposedBounds)
        constrained.origin.y = 0
        return constrained
    }
}

@MainActor
private final class TabStripStackView: NSStackView {
    override var mouseDownCanMoveWindow: Bool { false }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

// MARK: - Strip Icon Button (`+` / `⌄`)

@MainActor
private final class StripChromeIconButton: NSButton {
    private var trackingArea: NSTrackingArea?
    private var isHovered = false

    override var mouseDownCanMoveWindow: Bool { false }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        let localPoint = convert(event.locationInWindow, from: nil)
        if bounds.contains(localPoint) {
            super.mouseDown(with: event)
            return
        }
        let expandedBounds = bounds.insetBy(dx: -2, dy: -2)
        guard expandedBounds.contains(localPoint), isEnabled else { return }
        if let action {
            sendAction(action, to: target)
        }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 6
        isBordered = false
        translatesAutoresizingMaskIntoConstraints = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    func configure(
        symbolName: String,
        pointSize: CGFloat,
        weight: NSFont.Weight,
        accessibilityDescription: String,
        toolTip: String,
        target: AnyObject,
        action: Selector
    ) {
        image = NSImage(systemSymbolName: symbolName, accessibilityDescription: accessibilityDescription)?
            .withSymbolConfiguration(.init(pointSize: pointSize, weight: weight))
        self.toolTip = toolTip
        self.target = target
        self.action = action
        refreshAppearanceColors()
    }

    func refreshAppearanceColors() {
        contentTintColor = TabStripPalette.chromeIconTint
        effectiveAppearance.performAsCurrentDrawingAppearance {
            self.layer?.backgroundColor = self.isHovered
                ? TabStripPalette.chromeIconHoverBackground.cgColor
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
}

// MARK: - Tab Close Button (`×`)

@MainActor
private final class TabCloseButton: NSButton {
    private var trackingArea: NSTrackingArea?
    private var isHovered = false

    override var mouseDownCanMoveWindow: Bool { false }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        let localPoint = convert(event.locationInWindow, from: nil)
        if bounds.contains(localPoint) {
            super.mouseDown(with: event)
            return
        }
        let expandedBounds = bounds.insetBy(dx: -3, dy: -3)
        guard expandedBounds.contains(localPoint), isEnabled else { return }
        if let action {
            sendAction(action, to: target)
        }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 4
        isBordered = false
        image = NSImage(systemSymbolName: "xmark", accessibilityDescription: "Close Tab")?
            .withSymbolConfiguration(.init(pointSize: 8.5, weight: .semibold))
        translatesAutoresizingMaskIntoConstraints = false
        refreshAppearanceColors()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    func refreshAppearanceColors() {
        contentTintColor = isHovered ? TabStripPalette.activeTitleText : TabStripPalette.chromeIconTint
        effectiveAppearance.performAsCurrentDrawingAppearance {
            self.layer?.backgroundColor = self.isHovered
                ? TabStripPalette.closeButtonHoverBackground.cgColor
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
}

// MARK: - Brave Floating Tab Card

@MainActor
private final class TabCardView: NSView {
    let tabID: UUID
    private let faviconCache: FaviconCache

    var onSelect: ((UUID) -> Void)?
    var onClose: ((UUID) -> Void)?
    var onToggleMute: ((UUID) -> Void)?
    var onContextMenuRequested: ((UUID) -> NSMenu?)?
    var onMiddleClick: ((UUID) -> Void)?
    var onDragMoved: ((UUID, NSPoint) -> Void)?
    var onHoverChanged: ((Bool) -> Void)?

    private let faviconView = NSImageView()
    private let groupDotView = NSView()
    private let groupUnderlineView = NSView()
    private let titleLabel = NSTextField(labelWithString: "新分頁")
    private let muteButton = NSButton()
    private let closeButton = TabCloseButton()
    private let trailingDivider = NSView()
    private var widthConstraint: NSLayoutConstraint?
    private var faviconLeadingConstraint: NSLayoutConstraint?
    private var faviconCenterXConstraint: NSLayoutConstraint?
    private var titleTrailingToCloseConstraint: NSLayoutConstraint?
    private var titleTrailingToMuteConstraint: NSLayoutConstraint?
    private var titleTrailingToEdgeConstraint: NSLayoutConstraint?
    private var muteTrailingToCloseConstraint: NSLayoutConstraint?
    private var muteTrailingToEdgeConstraint: NSLayoutConstraint?
    private var trackingArea: NSTrackingArea?

    private var currentSnapshot: TabStripItemSnapshot?
    private var isHovered: Bool = false
    private var isDividerSuppressed: Bool = false
    private var dragOriginInWindow: NSPoint?
    private var isDraggingCard: Bool = false

    private(set) var displayedFaviconURL: String?

    var isPinnedCard: Bool {
        currentSnapshot?.isPinned ?? false
    }

    var isCloseButtonHidden: Bool {
        closeButton.isHidden
    }

    var closeButtonView: NSView {
        closeButton
    }

    var muteButtonView: NSView {
        muteButton
    }

    var isSelectedOrHovered: Bool {
        (currentSnapshot?.isSelected ?? false) || isHovered
    }

    override var mouseDownCanMoveWindow: Bool {
        false
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }

    func hitsCloseButton(atPointInCard localPoint: NSPoint) -> Bool {
        !closeButton.isHidden && closeButton.frame.insetBy(dx: -3, dy: -3).contains(localPoint)
    }

    func hitsMuteButton(atPointInCard localPoint: NSPoint) -> Bool {
        !muteButton.isHidden && muteButton.frame.insetBy(dx: -2, dy: -2).contains(localPoint)
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHidden, alphaValue > 0 else { return nil }
        let localPoint = convert(point, from: superview)
        guard bounds.contains(localPoint) else { return nil }
        if hitsCloseButton(atPointInCard: localPoint) {
            return closeButton
        }
        if hitsMuteButton(atPointInCard: localPoint) {
            return muteButton
        }
        return self
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        onContextMenuRequested?(tabID)
    }

    override func rightMouseDown(with event: NSEvent) {
        if let contextMenu = onContextMenuRequested?(tabID) {
            NSMenu.popUpContextMenu(contextMenu, with: event, for: self)
            return
        }
        super.rightMouseDown(with: event)
    }

    init(tabID: UUID, faviconCache: FaviconCache) {
        self.tabID = tabID
        self.faviconCache = faviconCache
        super.init(frame: .zero)
        setupView()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    private func setupView() {
        wantsLayer = true
        layer?.cornerRadius = 8
        layer?.maskedCorners = [
            .layerMinXMinYCorner,
            .layerMaxXMinYCorner,
            .layerMinXMaxYCorner,
            .layerMaxXMaxYCorner,
        ]
        translatesAutoresizingMaskIntoConstraints = false

        faviconView.image = FaviconCache.defaultGlobeImage()
        faviconView.imageScaling = .scaleProportionallyDown
        faviconView.contentTintColor = TabStripPalette.globeIconTint
        faviconView.translatesAutoresizingMaskIntoConstraints = false

        groupDotView.wantsLayer = true
        groupDotView.layer?.cornerRadius = 3
        groupDotView.isHidden = true
        groupDotView.translatesAutoresizingMaskIntoConstraints = false

        groupUnderlineView.wantsLayer = true
        groupUnderlineView.layer?.cornerRadius = 1.25
        groupUnderlineView.isHidden = true
        groupUnderlineView.translatesAutoresizingMaskIntoConstraints = false

        titleLabel.font = .systemFont(ofSize: 12, weight: .regular)
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        titleLabel.translatesAutoresizingMaskIntoConstraints = false

        muteButton.isBordered = false
        muteButton.image = NSImage(systemSymbolName: "speaker.slash.fill", accessibilityDescription: "取消靜音")?
            .withSymbolConfiguration(.init(pointSize: 9.5, weight: .semibold))
        muteButton.contentTintColor = TabStripPalette.chromeIconTint
        muteButton.target = self
        muteButton.action = #selector(handleToggleMute)
        muteButton.toolTip = "點擊開啟分頁音訊"
        muteButton.isHidden = true
        muteButton.translatesAutoresizingMaskIntoConstraints = false

        closeButton.target = self
        closeButton.action = #selector(handleClose)
        closeButton.isHidden = true

        trailingDivider.wantsLayer = true
        trailingDivider.translatesAutoresizingMaskIntoConstraints = false

        addSubview(groupUnderlineView)
        addSubview(groupDotView)
        addSubview(faviconView)
        addSubview(titleLabel)
        addSubview(muteButton)
        addSubview(closeButton)
        addSubview(trailingDivider)

        let width = widthAnchor.constraint(equalToConstant: TabStripView.maxTabWidth)
        widthConstraint = width

        let favLeading = faviconView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 9)
        let favCenterX = faviconView.centerXAnchor.constraint(equalTo: centerXAnchor)
        faviconLeadingConstraint = favLeading
        faviconCenterXConstraint = favCenterX

        let trailingClose = titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: closeButton.leadingAnchor, constant: -4)
        let trailingMute = titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: muteButton.leadingAnchor, constant: -4)
        let trailingEdge = titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -8)
        titleTrailingToCloseConstraint = trailingClose
        titleTrailingToMuteConstraint = trailingMute
        titleTrailingToEdgeConstraint = trailingEdge

        let muteToClose = muteButton.trailingAnchor.constraint(equalTo: closeButton.leadingAnchor, constant: -3)
        let muteToEdge = muteButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6)
        muteTrailingToCloseConstraint = muteToClose
        muteTrailingToEdgeConstraint = muteToEdge

        NSLayoutConstraint.activate([
            width,
            heightAnchor.constraint(equalToConstant: 30),

            groupUnderlineView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6),
            groupUnderlineView.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            groupUnderlineView.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -1),
            groupUnderlineView.heightAnchor.constraint(equalToConstant: 2.5),

            groupDotView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4),
            groupDotView.topAnchor.constraint(equalTo: topAnchor, constant: 4),
            groupDotView.widthAnchor.constraint(equalToConstant: 6),
            groupDotView.heightAnchor.constraint(equalToConstant: 6),

            favLeading,
            faviconView.centerYAnchor.constraint(equalTo: centerYAnchor),
            faviconView.widthAnchor.constraint(equalToConstant: 14),
            faviconView.heightAnchor.constraint(equalToConstant: 14),

            titleLabel.leadingAnchor.constraint(equalTo: faviconView.trailingAnchor, constant: 6),
            titleLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
            trailingEdge,

            muteButton.centerYAnchor.constraint(equalTo: centerYAnchor),
            muteButton.widthAnchor.constraint(equalToConstant: 15),
            muteButton.heightAnchor.constraint(equalToConstant: 15),
            muteToEdge,

            closeButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            closeButton.centerYAnchor.constraint(equalTo: centerYAnchor),
            closeButton.widthAnchor.constraint(equalToConstant: 16),
            closeButton.heightAnchor.constraint(equalToConstant: 16),

            trailingDivider.trailingAnchor.constraint(equalTo: trailingAnchor),
            trailingDivider.centerYAnchor.constraint(equalTo: centerYAnchor),
            trailingDivider.widthAnchor.constraint(equalToConstant: 1),
            trailingDivider.heightAnchor.constraint(equalToConstant: 16),
        ])

        refreshAppearanceColors()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshAppearanceColors()
    }

    func updateTargetWidth(_ width: CGFloat) {
        if widthConstraint?.constant != width {
            widthConstraint?.constant = width
        }
        let isPinned = currentSnapshot?.isPinned ?? false
        if isPinned {
            titleLabel.isHidden = true
            return
        }
        // When compressed very narrowly, hide the title label cleanly if space is tight, keeping favicon/close usable.
        let isUltraCompact = width <= 64
        titleLabel.isHidden = isUltraCompact && !isCloseButtonHidden
    }

    func apply(_ snapshot: TabStripItemSnapshot, animated: Bool) {
        let faviconChanged = currentSnapshot?.faviconURL != snapshot.faviconURL
        let loadingChanged = currentSnapshot?.isLoading != snapshot.isLoading
        let titleChanged = currentSnapshot?.title != snapshot.title
        let selectionChanged = currentSnapshot?.isSelected != snapshot.isSelected
        if currentSnapshot == snapshot {
            return
        }
        currentSnapshot = snapshot

        let prefix = snapshot.isLoading ? "● " : ""
        titleLabel.stringValue = "\(prefix)\(snapshot.title)"
        titleLabel.font = .systemFont(ofSize: 12, weight: snapshot.isSelected ? .medium : .regular)
        titleLabel.textColor = resolvedTitleColor(for: snapshot)

        var tooltipParts: [String] = [snapshot.title]
        if let groupName = snapshot.groupName, !groupName.isEmpty {
            tooltipParts.append("群組：\(groupName)")
        }
        if snapshot.isPinned {
            tooltipParts.append("已固定")
        }
        if snapshot.isAudioMuted {
            tooltipParts.append("已靜音")
        }
        toolTip = tooltipParts.joined(separator: " · ")

        let hasFaviconURL = !(snapshot.faviconURL?.isEmpty ?? true)
        if faviconChanged || loadingChanged || (!hasFaviconURL && (titleChanged || selectionChanged)) {
            updateFavicon(for: snapshot)
        }

        refreshInteractiveAppearance(animated: animated)
    }

    func setHovered(_ hovered: Bool) {
        guard isHovered != hovered else { return }
        isHovered = hovered
        refreshInteractiveAppearance(animated: false)
        onHoverChanged?(hovered)
    }

    func setTrailingDividerSuppressed(_ suppressed: Bool) {
        isDividerSuppressed = suppressed
        trailingDivider.isHidden = suppressed
    }

    func refreshAppearanceColors() {
        if let snapshot = currentSnapshot {
            titleLabel.textColor = resolvedTitleColor(for: snapshot)
            if snapshot.faviconURL?.isEmpty ?? true {
                applySmartFallbackIcon(for: snapshot)
            }
        }
        closeButton.refreshAppearanceColors()
        refreshInteractiveAppearance(animated: false)
    }

    private func resolvedTitleColor(for snapshot: TabStripItemSnapshot) -> NSColor {
        if snapshot.isHibernated {
            return TabStripPalette.hibernatedTitleText
        }
        return snapshot.isSelected ? TabStripPalette.activeTitleText : TabStripPalette.inactiveTitleText
    }

    private func applySmartFallbackIcon(for snapshot: TabStripItemSnapshot) {
        let trimmedTitle = snapshot.title.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedTitle.hasPrefix("設定") {
            let symbol = NSImage(systemSymbolName: "gearshape", accessibilityDescription: "設定")?
                .withSymbolConfiguration(.init(pointSize: 12.5, weight: .regular))
            faviconView.image = symbol ?? FaviconCache.defaultGlobeImage()
            faviconView.contentTintColor = TabStripPalette.smartIconTint
        } else if trimmedTitle == "新分頁" {
            let symbol = NSImage(systemSymbolName: "shield.lefthalf.filled", accessibilityDescription: "新分頁")?
                .withSymbolConfiguration(.init(pointSize: 12.5, weight: .regular))
            faviconView.image = symbol ?? FaviconCache.defaultGlobeImage()
            faviconView.contentTintColor = TabStripPalette.smartIconTint
        } else {
            faviconView.image = FaviconCache.defaultGlobeImage()
            faviconView.contentTintColor = TabStripPalette.globeIconTint
        }
    }

    private func updateFavicon(for snapshot: TabStripItemSnapshot) {
        displayedFaviconURL = snapshot.faviconURL
        guard let urlString = snapshot.faviconURL, !urlString.isEmpty else {
            applySmartFallbackIcon(for: snapshot)
            return
        }

        if let cached = faviconCache.cachedImage(for: urlString) {
            faviconView.image = cached
            faviconView.contentTintColor = nil
            return
        }

        applySmartFallbackIcon(for: snapshot)

        let expectedURL = urlString
        faviconCache.loadImage(for: urlString) { [weak self] image in
            guard let self, let latestSnapshot = self.currentSnapshot, latestSnapshot.faviconURL == expectedURL else {
                return
            }
            if let image {
                self.faviconView.image = image
                self.faviconView.contentTintColor = nil
            } else {
                self.applySmartFallbackIcon(for: latestSnapshot)
            }
        }
    }

    private func refreshInteractiveAppearance(animated: Bool) {
        let isSelected = currentSnapshot?.isSelected ?? false
        let isPinned = currentSnapshot?.isPinned ?? false
        let isMuted = currentSnapshot?.isAudioMuted ?? false
        let groupColor = currentSnapshot?.groupColor

        let showClose = !isPinned && (isSelected || isHovered)
        closeButton.isHidden = !showClose
        muteButton.isHidden = !isMuted
        muteButton.contentTintColor = isSelected ? TabStripPalette.activeTitleText : TabStripPalette.chromeIconTint

        faviconLeadingConstraint?.isActive = !isPinned
        faviconCenterXConstraint?.isActive = isPinned

        muteTrailingToCloseConstraint?.isActive = isMuted && showClose
        muteTrailingToEdgeConstraint?.isActive = isMuted && !showClose

        titleTrailingToMuteConstraint?.isActive = !isPinned && isMuted
        titleTrailingToCloseConstraint?.isActive = !isPinned && !isMuted && showClose
        titleTrailingToEdgeConstraint?.isActive = !isPinned && !isMuted && !showClose

        trailingDivider.isHidden = isSelected || isHovered || isDividerSuppressed

        if let groupColor, !isPinned {
            groupUnderlineView.isHidden = false
            groupDotView.isHidden = false
            groupUnderlineView.layer?.backgroundColor = groupColor.nsColor.cgColor
            groupDotView.layer?.backgroundColor = groupColor.nsColor.cgColor
        } else {
            groupUnderlineView.isHidden = true
            groupDotView.isHidden = true
        }

        if isPinned {
            titleLabel.isHidden = true
        } else if let currentWidth = widthConstraint?.constant, currentWidth <= 64 {
            titleLabel.isHidden = showClose
        } else {
            titleLabel.isHidden = false
        }

        var targetBackground = NSColor.clear.cgColor
        var targetBorder = NSColor.clear.cgColor
        var dividerColor = NSColor.clear.cgColor
        var isDarkAppearance = true

        effectiveAppearance.performAsCurrentDrawingAppearance {
            isDarkAppearance = self.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            if isSelected {
                targetBackground = TabStripPalette.activeCardBackground.cgColor
                targetBorder = TabStripPalette.activeCardBorder.cgColor
            } else if self.isHovered {
                targetBackground = TabStripPalette.hoverCardBackground.cgColor
            }
            dividerColor = TabStripPalette.tabDivider.cgColor
        }

        let showLightShadow = isSelected && !isDarkAppearance
        let update: @MainActor () -> Void = {
            self.layer?.backgroundColor = targetBackground
            self.layer?.borderWidth = isSelected ? 0.5 : 0
            self.layer?.borderColor = targetBorder
            self.layer?.shadowColor = showLightShadow ? NSColor.black.cgColor : nil
            self.layer?.shadowOpacity = showLightShadow ? 0.08 : 0
            self.layer?.shadowRadius = showLightShadow ? 2.0 : 0
            self.layer?.shadowOffset = showLightShadow ? CGSize(width: 0, height: -0.5) : .zero
            self.trailingDivider.layer?.backgroundColor = dividerColor
        }

        if animated {
            PrismMotion.animate(duration: PrismMotion.fastDuration, changes: update)
        } else {
            update()
        }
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
        setHovered(true)
    }

    override func mouseExited(with event: NSEvent) {
        setHovered(false)
    }

    override func mouseDown(with event: NSEvent) {
        if event.modifierFlags.contains(.control) {
            if let contextMenu = onContextMenuRequested?(tabID) {
                NSMenu.popUpContextMenu(contextMenu, with: event, for: self)
                return
            }
        }
        let locationInSelf = convert(event.locationInWindow, from: nil)
        if hitsCloseButton(atPointInCard: locationInSelf) || hitsMuteButton(atPointInCard: locationInSelf) {
            return
        }
        dragOriginInWindow = event.locationInWindow
        isDraggingCard = false
        onSelect?(tabID)
    }

    override func mouseDragged(with event: NSEvent) {
        guard let origin = dragOriginInWindow else { return }
        if !isDraggingCard {
            let deltaX = abs(event.locationInWindow.x - origin.x)
            guard deltaX >= 8 else { return }
            isDraggingCard = true
        }
        onDragMoved?(tabID, event.locationInWindow)
    }

    override func mouseUp(with event: NSEvent) {
        dragOriginInWindow = nil
        isDraggingCard = false
    }

    override func otherMouseUp(with event: NSEvent) {
        // Middle mouse button (buttonNumber == 2) closes the tab directly.
        if event.buttonNumber == 2 {
            onMiddleClick?(tabID)
            return
        }
        super.otherMouseUp(with: event)
    }

    @objc private func handleClose() {
        onClose?(tabID)
    }

    @objc private func handleToggleMute() {
        onToggleMute?(tabID)
    }
}
