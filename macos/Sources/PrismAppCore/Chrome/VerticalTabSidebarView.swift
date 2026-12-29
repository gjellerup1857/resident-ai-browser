import AppKit

/// Pure native AppKit Brave-style Vertical Tabs Sidebar (`220pt` wide, docked on the leading edge
/// beneath the toolbar/bookmarks bar when `useVerticalTabs == true`).
///
/// Shares the exact same `TabStripItemSnapshot` model and `TabStripViewDelegate` context menus,
/// supporting pinned tabs, color-coded tab groups, audio mute toggle, middle-click close,
/// right-click / Control+Click context menus, search button, and `+ 新增分頁`.
@MainActor
public final class VerticalTabSidebarView: NSView {
    public static let expandedWidth: CGFloat = 220
    private static let rowHeight: CGFloat = 32
    private static let rowSpacing: CGFloat = 3

    public weak var delegate: TabStripViewDelegate?
    public let faviconCache: FaviconCache
    public var onRequestDisableVerticalTabs: (() -> Void)?

    private let backgroundView = NSView()
    private let trailingSeparator = NSView()
    private let headerBar = NSView()
    private let headerTitleLabel = NSTextField(labelWithString: "分頁")
    private let searchButton = NSButton()
    private let horizontalToggleButton = NSButton()
    private let scrollView = NSScrollView()
    private let stackView = NSStackView()
    private let newTabButton = NSButton()

    private var widthConstraint: NSLayoutConstraint?
    private var rowViewsByID: [UUID: VerticalTabRowView] = [:]
    private var orderedIDs: [UUID] = []
    private var selectedID: UUID?

    public private(set) var isSidebarVisible: Bool = false

    public var renderedTabCount: Int {
        orderedIDs.count
    }

    public var renderedTabOrder: [UUID] {
        orderedIDs
    }

    public var tabSearchAnchorView: NSView {
        searchButton
    }

    public init(frame frameRect: NSRect = .zero, faviconCache: FaviconCache = .shared) {
        self.faviconCache = faviconCache
        super.init(frame: frameRect)
        setupHierarchy()
        setSidebarVisible(false)
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    private func setupHierarchy() {
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        setAccessibilityIdentifier("prism.verticalTabSidebar")

        backgroundView.wantsLayer = true
        backgroundView.translatesAutoresizingMaskIntoConstraints = false

        trailingSeparator.wantsLayer = true
        trailingSeparator.translatesAutoresizingMaskIntoConstraints = false

        headerBar.translatesAutoresizingMaskIntoConstraints = false

        headerTitleLabel.font = .systemFont(ofSize: 11.5, weight: .semibold)
        headerTitleLabel.translatesAutoresizingMaskIntoConstraints = false

        searchButton.isBordered = false
        searchButton.image = NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: "搜尋分頁")?
            .withSymbolConfiguration(.init(pointSize: 11.5, weight: .medium))
        searchButton.toolTip = "搜尋分頁"
        searchButton.target = self
        searchButton.action = #selector(handleTabSearchClicked)
        searchButton.translatesAutoresizingMaskIntoConstraints = false

        horizontalToggleButton.isBordered = false
        horizontalToggleButton.image = NSImage(systemSymbolName: "rectangle.topthird.inset.filled", accessibilityDescription: "切回水平分頁")?
            .withSymbolConfiguration(.init(pointSize: 11.5, weight: .medium))
        horizontalToggleButton.toolTip = "切回水平分頁"
        horizontalToggleButton.target = self
        horizontalToggleButton.action = #selector(handleSwitchToHorizontal)
        horizontalToggleButton.translatesAutoresizingMaskIntoConstraints = false

        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.translatesAutoresizingMaskIntoConstraints = false

        stackView.orientation = .vertical
        stackView.alignment = .leading
        stackView.distribution = .gravityAreas
        stackView.spacing = Self.rowSpacing
        stackView.edgeInsets = NSEdgeInsets(top: 6, left: 6, bottom: 6, right: 6)
        stackView.translatesAutoresizingMaskIntoConstraints = false

        let flippedClip = FlippedVerticalTabClipView()
        flippedClip.drawsBackground = false
        flippedClip.documentView = stackView
        scrollView.contentView = flippedClip

        newTabButton.wantsLayer = true
        newTabButton.layer?.cornerRadius = 7
        newTabButton.isBordered = false
        newTabButton.title = "  新增分頁"
        newTabButton.image = NSImage(systemSymbolName: "plus", accessibilityDescription: "新增分頁")?
            .withSymbolConfiguration(.init(pointSize: 11.5, weight: .medium))
        newTabButton.imagePosition = .imageLeading
        newTabButton.alignment = .left
        newTabButton.font = .systemFont(ofSize: 12, weight: .medium)
        newTabButton.target = self
        newTabButton.action = #selector(handleNewTabClicked)
        newTabButton.translatesAutoresizingMaskIntoConstraints = false
        newTabButton.setAccessibilityIdentifier("prism.verticalNewTabButton")

        headerBar.addSubview(headerTitleLabel)
        headerBar.addSubview(searchButton)
        headerBar.addSubview(horizontalToggleButton)

        addSubview(backgroundView)
        addSubview(headerBar)
        addSubview(scrollView)
        addSubview(newTabButton)
        addSubview(trailingSeparator)

        let width = widthAnchor.constraint(equalToConstant: 0)
        widthConstraint = width

        NSLayoutConstraint.activate([
            width,

            backgroundView.leadingAnchor.constraint(equalTo: leadingAnchor),
            backgroundView.trailingAnchor.constraint(equalTo: trailingAnchor),
            backgroundView.topAnchor.constraint(equalTo: topAnchor),
            backgroundView.bottomAnchor.constraint(equalTo: bottomAnchor),

            headerBar.leadingAnchor.constraint(equalTo: leadingAnchor),
            headerBar.trailingAnchor.constraint(equalTo: trailingSeparator.leadingAnchor),
            headerBar.topAnchor.constraint(equalTo: topAnchor),
            headerBar.heightAnchor.constraint(equalToConstant: 32),

            headerTitleLabel.leadingAnchor.constraint(equalTo: headerBar.leadingAnchor, constant: 12),
            headerTitleLabel.centerYAnchor.constraint(equalTo: headerBar.centerYAnchor),

            horizontalToggleButton.trailingAnchor.constraint(equalTo: headerBar.trailingAnchor, constant: -8),
            horizontalToggleButton.centerYAnchor.constraint(equalTo: headerBar.centerYAnchor),
            horizontalToggleButton.widthAnchor.constraint(equalToConstant: 22),
            horizontalToggleButton.heightAnchor.constraint(equalToConstant: 22),

            searchButton.trailingAnchor.constraint(equalTo: horizontalToggleButton.leadingAnchor, constant: -4),
            searchButton.centerYAnchor.constraint(equalTo: headerBar.centerYAnchor),
            searchButton.widthAnchor.constraint(equalToConstant: 22),
            searchButton.heightAnchor.constraint(equalToConstant: 22),

            scrollView.leadingAnchor.constraint(equalTo: leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: trailingSeparator.leadingAnchor),
            scrollView.topAnchor.constraint(equalTo: headerBar.bottomAnchor),
            scrollView.bottomAnchor.constraint(equalTo: newTabButton.topAnchor, constant: -6),

            stackView.leadingAnchor.constraint(equalTo: flippedClip.leadingAnchor),
            stackView.trailingAnchor.constraint(equalTo: flippedClip.trailingAnchor),
            stackView.topAnchor.constraint(equalTo: flippedClip.topAnchor),
            stackView.widthAnchor.constraint(equalTo: scrollView.widthAnchor),

            newTabButton.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            newTabButton.trailingAnchor.constraint(equalTo: trailingSeparator.leadingAnchor, constant: -8),
            newTabButton.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -8),
            newTabButton.heightAnchor.constraint(equalToConstant: 30),

            trailingSeparator.trailingAnchor.constraint(equalTo: trailingAnchor),
            trailingSeparator.topAnchor.constraint(equalTo: topAnchor),
            trailingSeparator.bottomAnchor.constraint(equalTo: bottomAnchor),
            trailingSeparator.widthAnchor.constraint(equalToConstant: 1),
        ])

        applyAppearanceColors()
    }

    public func setSidebarVisible(_ visible: Bool) {
        isSidebarVisible = visible
        isHidden = !visible
        let targetWidth: CGFloat = visible ? Self.expandedWidth : 0
        if widthConstraint?.constant != targetWidth {
            widthConstraint?.constant = targetWidth
        }
        needsLayout = true
    }

    public func syncTabs(_ snapshots: [TabStripItemSnapshot], hostStripView: TabStripView) {
        let incomingIDs = snapshots.map(\.id)
        let incomingSet = Set(incomingIDs)

        for existingID in orderedIDs where !incomingSet.contains(existingID) {
            if let row = rowViewsByID.removeValue(forKey: existingID) {
                stackView.removeArrangedSubview(row)
                row.removeFromSuperview()
            }
        }

        var newSelectedID: UUID?
        for (index, snapshot) in snapshots.enumerated() {
            if snapshot.isSelected {
                newSelectedID = snapshot.id
            }
            if let row = rowViewsByID[snapshot.id] {
                row.apply(snapshot)
                if stackView.arrangedSubviews.indices.contains(index),
                   stackView.arrangedSubviews[index] !== row
                {
                    stackView.removeArrangedSubview(row)
                    stackView.insertArrangedSubview(row, at: index)
                }
            } else {
                let row = VerticalTabRowView(tabID: snapshot.id, faviconCache: faviconCache)
                row.onSelect = { [weak self, weak hostStripView] id in
                    guard let self, let hostStripView else { return }
                    self.delegate?.tabStripView(hostStripView, didSelectTabWithID: id)
                }
                row.onClose = { [weak self, weak hostStripView] id in
                    guard let self, let hostStripView else { return }
                    self.delegate?.tabStripView(hostStripView, didCloseTabWithID: id)
                }
                row.onToggleMute = { [weak self, weak hostStripView] id in
                    guard let self, let hostStripView else { return }
                    self.delegate?.tabStripView(hostStripView, didToggleMuteForTabWithID: id)
                }
                row.onContextMenuRequested = { [weak self, weak hostStripView] id in
                    guard let self, let hostStripView else { return nil }
                    return self.delegate?.tabStripView(hostStripView, contextMenuForTabWithID: id)
                }
                row.apply(snapshot)
                rowViewsByID[snapshot.id] = row
                if index <= stackView.arrangedSubviews.count {
                    stackView.insertArrangedSubview(row, at: index)
                } else {
                    stackView.addArrangedSubview(row)
                }
                row.widthAnchor.constraint(equalTo: stackView.widthAnchor, constant: -12).isActive = true
            }
        }

        orderedIDs = incomingIDs
        selectedID = newSelectedID
        headerTitleLabel.stringValue = "分頁 (\(snapshots.count))"
    }

    public func updateTab(_ snapshot: TabStripItemSnapshot) {
        if snapshot.isSelected {
            selectedID = snapshot.id
        } else if selectedID == snapshot.id {
            selectedID = nil
        }
        rowViewsByID[snapshot.id]?.apply(snapshot)
    }

    public override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyAppearanceColors()
    }

    private func applyAppearanceColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let isDark = self.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            self.backgroundView.layer?.backgroundColor = (
                isDark
                    ? NSColor(srgbRed: 0x1B / 255.0, green: 0x1C / 255.0, blue: 0x20 / 255.0, alpha: 1.0)
                    : NSColor(srgbRed: 0xEE / 255.0, green: 0xF0 / 255.0, blue: 0xF4 / 255.0, alpha: 1.0)
            ).cgColor
            self.trailingSeparator.layer?.backgroundColor = (
                isDark ? NSColor.white.withAlphaComponent(0.08) : NSColor.black.withAlphaComponent(0.10)
            ).cgColor
            self.newTabButton.layer?.backgroundColor = (
                isDark ? NSColor.white.withAlphaComponent(0.06) : NSColor.black.withAlphaComponent(0.05)
            ).cgColor
        }
        headerTitleLabel.textColor = .secondaryLabelColor
        searchButton.contentTintColor = .secondaryLabelColor
        horizontalToggleButton.contentTintColor = .secondaryLabelColor
        newTabButton.contentTintColor = .labelColor
        for row in rowViewsByID.values {
            row.refreshAppearanceColors()
        }
    }

    /// Reference to the paired horizontal `TabStripView` forwarded into `TabStripViewDelegate` calls.
    public weak var pairedHorizontalStripView: TabStripView?

    @objc private func handleNewTabClicked() {
        guard let strip = pairedHorizontalStripView else { return }
        delegate?.tabStripViewDidRequestNewTab(strip)
    }

    @objc private func handleTabSearchClicked() {
        guard let strip = pairedHorizontalStripView else { return }
        delegate?.tabStripView(strip, didClickTabSearchButton: searchButton)
    }

    @objc private func handleSwitchToHorizontal() {
        onRequestDisableVerticalTabs?()
    }
}

@MainActor
private final class FlippedVerticalTabClipView: NSClipView {
    override var isFlipped: Bool { true }
}

@MainActor
private final class VerticalTabRowView: NSView {
    let tabID: UUID
    private let faviconCache: FaviconCache

    var onSelect: ((UUID) -> Void)?
    var onClose: ((UUID) -> Void)?
    var onToggleMute: ((UUID) -> Void)?
    var onContextMenuRequested: ((UUID) -> NSMenu?)?

    private let groupStripe = NSView()
    private let pinIcon = NSImageView()
    private let faviconView = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "新分頁")
    private let groupTagLabel = NSTextField(labelWithString: "")
    private let muteButton = NSButton()
    private let closeButton = NSButton()
    private var trackingArea: NSTrackingArea?

    private var currentSnapshot: TabStripItemSnapshot?
    private var isHovered = false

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
        layer?.cornerRadius = 7
        translatesAutoresizingMaskIntoConstraints = false

        groupStripe.wantsLayer = true
        groupStripe.layer?.cornerRadius = 1.5
        groupStripe.isHidden = true
        groupStripe.translatesAutoresizingMaskIntoConstraints = false

        pinIcon.image = NSImage(systemSymbolName: "pin.fill", accessibilityDescription: "已固定")?
            .withSymbolConfiguration(.init(pointSize: 9, weight: .semibold))
        pinIcon.contentTintColor = .secondaryLabelColor
        pinIcon.isHidden = true
        pinIcon.translatesAutoresizingMaskIntoConstraints = false

        faviconView.image = FaviconCache.defaultGlobeImage()
        faviconView.imageScaling = .scaleProportionallyDown
        faviconView.translatesAutoresizingMaskIntoConstraints = false

        titleLabel.font = .systemFont(ofSize: 12, weight: .regular)
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        titleLabel.translatesAutoresizingMaskIntoConstraints = false

        groupTagLabel.font = .systemFont(ofSize: 9.5, weight: .semibold)
        groupTagLabel.wantsLayer = true
        groupTagLabel.layer?.cornerRadius = 4
        groupTagLabel.isHidden = true
        groupTagLabel.setContentHuggingPriority(.required, for: .horizontal)
        groupTagLabel.translatesAutoresizingMaskIntoConstraints = false

        muteButton.isBordered = false
        muteButton.image = NSImage(systemSymbolName: "speaker.slash.fill", accessibilityDescription: "靜音")?
            .withSymbolConfiguration(.init(pointSize: 10, weight: .semibold))
        muteButton.target = self
        muteButton.action = #selector(handleToggleMute)
        muteButton.isHidden = true
        muteButton.translatesAutoresizingMaskIntoConstraints = false

        closeButton.isBordered = false
        closeButton.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: "關閉分頁")?
            .withSymbolConfiguration(.init(pointSize: 9, weight: .semibold))
        closeButton.target = self
        closeButton.action = #selector(handleClose)
        closeButton.isHidden = true
        closeButton.translatesAutoresizingMaskIntoConstraints = false

        addSubview(groupStripe)
        addSubview(faviconView)
        addSubview(titleLabel)
        addSubview(groupTagLabel)
        addSubview(pinIcon)
        addSubview(muteButton)
        addSubview(closeButton)

        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 32),

            groupStripe.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2),
            groupStripe.topAnchor.constraint(equalTo: topAnchor, constant: 5),
            groupStripe.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -5),
            groupStripe.widthAnchor.constraint(equalToConstant: 3),

            faviconView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            faviconView.centerYAnchor.constraint(equalTo: centerYAnchor),
            faviconView.widthAnchor.constraint(equalToConstant: 14),
            faviconView.heightAnchor.constraint(equalToConstant: 14),

            titleLabel.leadingAnchor.constraint(equalTo: faviconView.trailingAnchor, constant: 7),
            titleLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
            titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: groupTagLabel.leadingAnchor, constant: -4),

            groupTagLabel.trailingAnchor.constraint(lessThanOrEqualTo: muteButton.leadingAnchor, constant: -4),
            groupTagLabel.centerYAnchor.constraint(equalTo: centerYAnchor),

            pinIcon.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            pinIcon.centerYAnchor.constraint(equalTo: centerYAnchor),
            pinIcon.widthAnchor.constraint(equalToConstant: 11),
            pinIcon.heightAnchor.constraint(equalToConstant: 11),

            muteButton.trailingAnchor.constraint(equalTo: closeButton.leadingAnchor, constant: -2),
            muteButton.centerYAnchor.constraint(equalTo: centerYAnchor),
            muteButton.widthAnchor.constraint(equalToConstant: 16),
            muteButton.heightAnchor.constraint(equalToConstant: 16),

            closeButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            closeButton.centerYAnchor.constraint(equalTo: centerYAnchor),
            closeButton.widthAnchor.constraint(equalToConstant: 16),
            closeButton.heightAnchor.constraint(equalToConstant: 16),
        ])

        refreshAppearanceColors()
    }

    func apply(_ snapshot: TabStripItemSnapshot) {
        let faviconChanged = currentSnapshot?.faviconURL != snapshot.faviconURL
        if currentSnapshot == snapshot { return }
        currentSnapshot = snapshot

        let prefix = snapshot.isLoading ? "● " : ""
        titleLabel.stringValue = "\(prefix)\(snapshot.title)"
        titleLabel.font = .systemFont(ofSize: 12, weight: snapshot.isSelected ? .medium : .regular)
        toolTip = snapshot.title

        if let groupColor = snapshot.groupColor, let groupName = snapshot.groupName, !snapshot.isPinned {
            groupStripe.isHidden = false
            groupStripe.layer?.backgroundColor = groupColor.nsColor.cgColor
            groupTagLabel.isHidden = false
            groupTagLabel.stringValue = " \(groupName) "
            groupTagLabel.textColor = groupColor.nsColor
        } else {
            groupStripe.isHidden = true
            groupTagLabel.isHidden = true
        }

        pinIcon.isHidden = !snapshot.isPinned
        muteButton.isHidden = !snapshot.isAudioMuted

        if faviconChanged || (snapshot.faviconURL?.isEmpty ?? true) {
            if let urlString = snapshot.faviconURL, !urlString.isEmpty {
                if let cached = faviconCache.cachedImage(for: urlString) {
                    faviconView.image = cached
                    faviconView.contentTintColor = nil
                } else {
                    faviconView.image = FaviconCache.defaultGlobeImage()
                    faviconView.contentTintColor = .secondaryLabelColor
                    let expected = urlString
                    faviconCache.loadImage(for: urlString) { [weak self] image in
                        guard let self, self.currentSnapshot?.faviconURL == expected else { return }
                        if let image {
                            self.faviconView.image = image
                            self.faviconView.contentTintColor = nil
                        }
                    }
                }
            } else {
                faviconView.image = FaviconCache.defaultGlobeImage()
                faviconView.contentTintColor = .secondaryLabelColor
            }
        }

        refreshAppearanceColors()
    }

    func refreshAppearanceColors() {
        let isSelected = currentSnapshot?.isSelected ?? false
        let isPinned = currentSnapshot?.isPinned ?? false
        closeButton.isHidden = isPinned || !(isSelected || isHovered)
        titleLabel.textColor = isSelected ? .labelColor : .secondaryLabelColor
        closeButton.contentTintColor = .secondaryLabelColor
        muteButton.contentTintColor = .secondaryLabelColor

        effectiveAppearance.performAsCurrentDrawingAppearance {
            let isDark = self.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            if isSelected {
                self.layer?.backgroundColor = (
                    isDark
                        ? NSColor(srgbRed: 0x33 / 255.0, green: 0x35 / 255.0, blue: 0x3C / 255.0, alpha: 1.0)
                        : NSColor.white
                ).cgColor
            } else if self.isHovered {
                self.layer?.backgroundColor = (
                    isDark
                        ? NSColor.white.withAlphaComponent(0.06)
                        : NSColor.black.withAlphaComponent(0.05)
                ).cgColor
            } else {
                self.layer?.backgroundColor = NSColor.clear.cgColor
            }
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingArea { removeTrackingArea(existing) }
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
        onContextMenuRequested?(tabID)
    }

    override func rightMouseDown(with event: NSEvent) {
        if let contextMenu = onContextMenuRequested?(tabID) {
            NSMenu.popUpContextMenu(contextMenu, with: event, for: self)
            return
        }
        super.rightMouseDown(with: event)
    }

    override func mouseDown(with event: NSEvent) {
        if event.modifierFlags.contains(.control) {
            if let contextMenu = onContextMenuRequested?(tabID) {
                NSMenu.popUpContextMenu(contextMenu, with: event, for: self)
                return
            }
        }
        onSelect?(tabID)
    }

    override func otherMouseUp(with event: NSEvent) {
        if event.buttonNumber == 2 {
            onClose?(tabID)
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
