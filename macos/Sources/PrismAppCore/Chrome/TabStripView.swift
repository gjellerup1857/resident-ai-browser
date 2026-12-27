import AppKit

/// Lightweight value snapshot rendered by a single pill in `TabStripView`.
public struct TabStripItemSnapshot: Equatable, Sendable {
    public let id: UUID
    public let title: String
    public let isLoading: Bool
    public let blockedCount: Int
    public let isSelected: Bool

    public init(id: UUID, title: String, isLoading: Bool, blockedCount: Int, isSelected: Bool) {
        self.id = id
        self.title = title
        self.isLoading = isLoading
        self.blockedCount = blockedCount
        self.isSelected = isSelected
    }
}

@MainActor
public protocol TabStripViewDelegate: AnyObject {
    func tabStripView(_ view: TabStripView, didSelectTabWithID id: UUID)
    func tabStripView(_ view: TabStripView, didCloseTabWithID id: UUID)
    func tabStripViewDidRequestNewTab(_ view: TabStripView)
}

/// High-performance horizontally scrollable AppKit tab strip built for 30+ open tabs.
/// Uses O(1) incremental updates per tab ID instead of rebuilding the view hierarchy.
@MainActor
public final class TabStripView: NSView {
    public weak var delegate: TabStripViewDelegate?

    private let backgroundEffect = NSVisualEffectView()
    private let scrollView = NSScrollView()
    private let stackView = NSStackView()
    private let newTabButton = NSButton()
    private let bottomSeparator = NSBox()

    private var pillViewsByID: [UUID: TabPillView] = [:]
    private var orderedIDs: [UUID] = []
    private var selectedID: UUID?

    public var renderedTabCount: Int {
        orderedIDs.count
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

        backgroundEffect.material = .titlebar
        backgroundEffect.blendingMode = .behindWindow
        backgroundEffect.state = .followsWindowActiveState
        backgroundEffect.translatesAutoresizingMaskIntoConstraints = false
        addSubview(backgroundEffect)

        scrollView.hasHorizontalScroller = false
        scrollView.hasVerticalScroller = false
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.translatesAutoresizingMaskIntoConstraints = false

        stackView.orientation = .horizontal
        stackView.alignment = .centerY
        stackView.distribution = .fill
        stackView.spacing = 6
        stackView.edgeInsets = NSEdgeInsets(top: 4, left: 8, bottom: 4, right: 8)
        stackView.translatesAutoresizingMaskIntoConstraints = false

        let clipView = NSClipView()
        clipView.drawsBackground = false
        clipView.documentView = stackView
        scrollView.contentView = clipView

        newTabButton.bezelStyle = .texturedRounded
        newTabButton.isBordered = false
        newTabButton.image = NSImage(systemSymbolName: "plus", accessibilityDescription: "New Tab")
        newTabButton.toolTip = "New Tab (⌘T)"
        newTabButton.target = self
        newTabButton.action = #selector(handleNewTabClicked)
        newTabButton.translatesAutoresizingMaskIntoConstraints = false
        newTabButton.setAccessibilityIdentifier("prism.newTabButton")

        bottomSeparator.boxType = .separator
        bottomSeparator.translatesAutoresizingMaskIntoConstraints = false

        backgroundEffect.addSubview(scrollView)
        backgroundEffect.addSubview(newTabButton)
        backgroundEffect.addSubview(bottomSeparator)

        NSLayoutConstraint.activate([
            backgroundEffect.leadingAnchor.constraint(equalTo: leadingAnchor),
            backgroundEffect.trailingAnchor.constraint(equalTo: trailingAnchor),
            backgroundEffect.topAnchor.constraint(equalTo: topAnchor),
            backgroundEffect.bottomAnchor.constraint(equalTo: bottomAnchor),

            scrollView.leadingAnchor.constraint(equalTo: backgroundEffect.leadingAnchor),
            scrollView.topAnchor.constraint(equalTo: backgroundEffect.topAnchor),
            scrollView.bottomAnchor.constraint(equalTo: bottomSeparator.topAnchor),
            scrollView.trailingAnchor.constraint(equalTo: newTabButton.leadingAnchor, constant: -4),

            stackView.topAnchor.constraint(equalTo: clipView.topAnchor),
            stackView.bottomAnchor.constraint(equalTo: clipView.bottomAnchor),
            stackView.leadingAnchor.constraint(equalTo: clipView.leadingAnchor),
            stackView.heightAnchor.constraint(equalTo: scrollView.heightAnchor),

            newTabButton.trailingAnchor.constraint(equalTo: backgroundEffect.trailingAnchor, constant: -8),
            newTabButton.centerYAnchor.constraint(equalTo: scrollView.centerYAnchor),
            newTabButton.widthAnchor.constraint(equalToConstant: 26),
            newTabButton.heightAnchor.constraint(equalToConstant: 24),

            bottomSeparator.leadingAnchor.constraint(equalTo: backgroundEffect.leadingAnchor),
            bottomSeparator.trailingAnchor.constraint(equalTo: backgroundEffect.trailingAnchor),
            bottomSeparator.bottomAnchor.constraint(equalTo: backgroundEffect.bottomAnchor),
            bottomSeparator.heightAnchor.constraint(equalToConstant: 1),
        ])
    }

    public func syncTabs(_ snapshots: [TabStripItemSnapshot], animated: Bool = false) {
        let incomingIDs = snapshots.map(\.id)
        let incomingSet = Set(incomingIDs)

        // Remove closed pills incrementally.
        for existingID in orderedIDs where !incomingSet.contains(existingID) {
            if let pill = pillViewsByID.removeValue(forKey: existingID) {
                stackView.removeArrangedSubview(pill)
                pill.removeFromSuperview()
            }
        }

        // Insert new pills or update changed pills in place.
        var newSelectedID: UUID?
        for (index, snapshot) in snapshots.enumerated() {
            if snapshot.isSelected {
                newSelectedID = snapshot.id
            }

            if let pill = pillViewsByID[snapshot.id] {
                pill.apply(snapshot, animated: animated)
                if stackView.arrangedSubviews.indices.contains(index),
                   stackView.arrangedSubviews[index] !== pill {
                    stackView.removeArrangedSubview(pill)
                    stackView.insertArrangedSubview(pill, at: index)
                }
            } else {
                let pill = TabPillView(tabID: snapshot.id)
                pill.onSelect = { [weak self] id in
                    guard let self else { return }
                    self.delegate?.tabStripView(self, didSelectTabWithID: id)
                }
                pill.onClose = { [weak self] id in
                    guard let self else { return }
                    self.delegate?.tabStripView(self, didCloseTabWithID: id)
                }
                pill.apply(snapshot, animated: false)
                pillViewsByID[snapshot.id] = pill
                if index <= stackView.arrangedSubviews.count {
                    stackView.insertArrangedSubview(pill, at: index)
                } else {
                    stackView.addArrangedSubview(pill)
                }
            }
        }

        orderedIDs = incomingIDs
        let selectionChanged = selectedID != newSelectedID
        selectedID = newSelectedID

        if selectionChanged, let activeID = newSelectedID, let activePill = pillViewsByID[activeID] {
            stackView.layoutSubtreeIfNeeded()
            activePill.scrollToVisible(activePill.bounds)
        }
    }

    /// O(1) single-tab metadata update without touching sibling tabs.
    public func updateTab(_ snapshot: TabStripItemSnapshot, animated: Bool = false) {
        pillViewsByID[snapshot.id]?.apply(snapshot, animated: animated)
    }

    @objc private func handleNewTabClicked() {
        delegate?.tabStripViewDidRequestNewTab(self)
    }
}

@MainActor
private final class TabPillView: NSView {
    let tabID: UUID
    var onSelect: ((UUID) -> Void)?
    var onClose: ((UUID) -> Void)?

    private let titleLabel = NSTextField(labelWithString: "New Tab")
    private let blockedBadge = NSTextField(labelWithString: "")
    private let closeButton = NSButton()
    private var currentSnapshot: TabStripItemSnapshot?

    init(tabID: UUID) {
        self.tabID = tabID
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

        titleLabel.font = .systemFont(ofSize: 12, weight: .regular)
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        titleLabel.translatesAutoresizingMaskIntoConstraints = false

        blockedBadge.font = .monospacedDigitSystemFont(ofSize: 10, weight: .semibold)
        blockedBadge.textColor = .secondaryLabelColor
        blockedBadge.isHidden = true
        blockedBadge.translatesAutoresizingMaskIntoConstraints = false

        closeButton.isBordered = false
        closeButton.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: "Close Tab")
        closeButton.symbolConfiguration = .init(pointSize: 9, weight: .semibold)
        closeButton.contentTintColor = .secondaryLabelColor
        closeButton.target = self
        closeButton.action = #selector(handleClose)
        closeButton.translatesAutoresizingMaskIntoConstraints = false

        addSubview(titleLabel)
        addSubview(blockedBadge)
        addSubview(closeButton)

        NSLayoutConstraint.activate([
            widthAnchor.constraint(greaterThanOrEqualToConstant: 120),
            widthAnchor.constraint(lessThanOrEqualToConstant: 185),
            heightAnchor.constraint(equalToConstant: 26),

            titleLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            titleLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
            titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: blockedBadge.leadingAnchor, constant: -4),

            blockedBadge.trailingAnchor.constraint(equalTo: closeButton.leadingAnchor, constant: -4),
            blockedBadge.centerYAnchor.constraint(equalTo: centerYAnchor),

            closeButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            closeButton.centerYAnchor.constraint(equalTo: centerYAnchor),
            closeButton.widthAnchor.constraint(equalToConstant: 16),
            closeButton.heightAnchor.constraint(equalToConstant: 16),
        ])
    }

    func apply(_ snapshot: TabStripItemSnapshot, animated: Bool) {
        if currentSnapshot == snapshot {
            return
        }
        currentSnapshot = snapshot

        titleLabel.stringValue = snapshot.isLoading ? "● \(snapshot.title)" : snapshot.title
        titleLabel.font = .systemFont(ofSize: 12, weight: snapshot.isSelected ? .medium : .regular)

        if snapshot.blockedCount > 0 {
            blockedBadge.stringValue = "\(snapshot.blockedCount)"
            blockedBadge.isHidden = false
        } else {
            blockedBadge.stringValue = ""
            blockedBadge.isHidden = true
        }

        let targetBackground = snapshot.isSelected
            ? NSColor.controlBackgroundColor.withAlphaComponent(0.92).cgColor
            : NSColor.quaternaryLabelColor.withAlphaComponent(0.22).cgColor
        let targetBorder = snapshot.isSelected
            ? NSColor.separatorColor.cgColor
            : NSColor.clear.cgColor

        let updateAppearance: @MainActor () -> Void = {
            self.layer?.backgroundColor = targetBackground
            self.layer?.borderWidth = snapshot.isSelected ? 0.5 : 0
            self.layer?.borderColor = targetBorder
        }

        if animated {
            PrismMotion.animate(duration: PrismMotion.fastDuration, changes: updateAppearance)
        } else {
            updateAppearance()
        }
    }

    override func mouseDown(with event: NSEvent) {
        onSelect?(tabID)
    }

    @objc private func handleClose() {
        onClose?(tabID)
    }
}
