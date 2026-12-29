import AppKit

@MainActor
public protocol FindBarViewDelegate: AnyObject {
    func findBar(_ view: FindBarView, didSearch query: String, forward: Bool, findNext: Bool)
    func findBarDidRequestClose(_ view: FindBarView)
}

/// Pure native AppKit floating Find Bar (`⌘F`), anchored at the top-right corner of web content.
/// Supports incremental search, previous/next navigation, and `Esc` dismissal.
@MainActor
public final class FindBarView: NSView, NSTextFieldDelegate {
    public weak var delegate: FindBarViewDelegate?

    private let backgroundEffect = NSVisualEffectView()
    private let searchIconView = NSImageView()
    private let searchField = FindBarTextField()
    private let previousButton = NSButton()
    private let nextButton = NSButton()
    private let closeButton = NSButton()
    private var lastCommittedQuery: String = ""

    public var isFindBarVisible: Bool {
        !isHidden
    }

    public var searchQuery: String {
        get { searchField.stringValue }
        set { searchField.stringValue = newValue }
    }

    public override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setupHierarchy()
        isHidden = true
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    private func setupHierarchy() {
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.cornerRadius = 10
        layer?.borderWidth = 0.75
        layer?.borderColor = NSColor.separatorColor.cgColor
        layer?.masksToBounds = false

        shadow = NSShadow()
        shadow?.shadowColor = NSColor.black.withAlphaComponent(0.18)
        shadow?.shadowOffset = NSSize(width: 0, height: -2)
        shadow?.shadowBlurRadius = 10

        backgroundEffect.material = .popover
        backgroundEffect.blendingMode = .withinWindow
        backgroundEffect.state = .active
        backgroundEffect.wantsLayer = true
        backgroundEffect.layer?.cornerRadius = 10
        backgroundEffect.layer?.masksToBounds = true
        backgroundEffect.translatesAutoresizingMaskIntoConstraints = false
        addSubview(backgroundEffect)

        searchIconView.image = NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: "Find in Page")?
            .withSymbolConfiguration(.init(pointSize: 12, weight: .medium))
        searchIconView.contentTintColor = .secondaryLabelColor
        searchIconView.translatesAutoresizingMaskIntoConstraints = false

        searchField.isBordered = false
        searchField.drawsBackground = false
        searchField.focusRingType = .none
        searchField.font = .systemFont(ofSize: 13)
        searchField.placeholderString = "在頁面中尋找…"
        searchField.usesSingleLineMode = true
        searchField.lineBreakMode = .byTruncatingTail
        searchField.delegate = self
        searchField.translatesAutoresizingMaskIntoConstraints = false
        searchField.setAccessibilityIdentifier("prism.findBar.searchField")
        searchField.onEscapePressed = { [weak self] in
            guard let self else { return }
            self.delegate?.findBarDidRequestClose(self)
        }

        configureButton(
            previousButton,
            symbol: "chevron.up",
            tooltip: "上一個符合項目 (⇧Enter)",
            identifier: "prism.findBar.previousButton",
            action: #selector(handleFindPrevious)
        )
        configureButton(
            nextButton,
            symbol: "chevron.down",
            tooltip: "下一個符合項目 (Enter)",
            identifier: "prism.findBar.nextButton",
            action: #selector(handleFindNext)
        )
        configureButton(
            closeButton,
            symbol: "xmark",
            tooltip: "關閉頁內搜尋 (Esc)",
            identifier: "prism.findBar.closeButton",
            action: #selector(handleClose)
        )

        let divider = NSBox()
        divider.boxType = .separator
        divider.translatesAutoresizingMaskIntoConstraints = false

        backgroundEffect.addSubview(searchIconView)
        backgroundEffect.addSubview(searchField)
        backgroundEffect.addSubview(divider)
        backgroundEffect.addSubview(previousButton)
        backgroundEffect.addSubview(nextButton)
        backgroundEffect.addSubview(closeButton)

        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 320),
            heightAnchor.constraint(equalToConstant: 38),

            backgroundEffect.leadingAnchor.constraint(equalTo: leadingAnchor),
            backgroundEffect.trailingAnchor.constraint(equalTo: trailingAnchor),
            backgroundEffect.topAnchor.constraint(equalTo: topAnchor),
            backgroundEffect.bottomAnchor.constraint(equalTo: bottomAnchor),

            searchIconView.leadingAnchor.constraint(equalTo: backgroundEffect.leadingAnchor, constant: 10),
            searchIconView.centerYAnchor.constraint(equalTo: backgroundEffect.centerYAnchor),
            searchIconView.widthAnchor.constraint(equalToConstant: 14),
            searchIconView.heightAnchor.constraint(equalToConstant: 14),

            searchField.leadingAnchor.constraint(equalTo: searchIconView.trailingAnchor, constant: 6),
            searchField.centerYAnchor.constraint(equalTo: backgroundEffect.centerYAnchor),
            searchField.trailingAnchor.constraint(equalTo: divider.leadingAnchor, constant: -6),

            divider.trailingAnchor.constraint(equalTo: previousButton.leadingAnchor, constant: -4),
            divider.centerYAnchor.constraint(equalTo: backgroundEffect.centerYAnchor),
            divider.widthAnchor.constraint(equalToConstant: 1),
            divider.heightAnchor.constraint(equalToConstant: 18),

            previousButton.trailingAnchor.constraint(equalTo: nextButton.leadingAnchor, constant: -2),
            previousButton.centerYAnchor.constraint(equalTo: backgroundEffect.centerYAnchor),
            previousButton.widthAnchor.constraint(equalToConstant: 24),
            previousButton.heightAnchor.constraint(equalToConstant: 24),

            nextButton.trailingAnchor.constraint(equalTo: closeButton.leadingAnchor, constant: -2),
            nextButton.centerYAnchor.constraint(equalTo: backgroundEffect.centerYAnchor),
            nextButton.widthAnchor.constraint(equalToConstant: 24),
            nextButton.heightAnchor.constraint(equalToConstant: 24),

            closeButton.trailingAnchor.constraint(equalTo: backgroundEffect.trailingAnchor, constant: -6),
            closeButton.centerYAnchor.constraint(equalTo: backgroundEffect.centerYAnchor),
            closeButton.widthAnchor.constraint(equalToConstant: 24),
            closeButton.heightAnchor.constraint(equalToConstant: 24),
        ])

        setAccessibilityIdentifier("prism.findBar")
    }

    private func configureButton(
        _ button: NSButton,
        symbol: String,
        tooltip: String,
        identifier: String,
        action: Selector
    ) {
        button.isBordered = false
        button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: tooltip)?
            .withSymbolConfiguration(.init(pointSize: 11, weight: .semibold))
        button.contentTintColor = .secondaryLabelColor
        button.toolTip = tooltip
        button.target = self
        button.action = action
        button.translatesAutoresizingMaskIntoConstraints = false
        button.setAccessibilityIdentifier(identifier)
    }

    public func presentAndFocus() {
        isHidden = false
        window?.makeFirstResponder(searchField)
        searchField.selectText(nil)
    }

    public func dismiss() {
        lastCommittedQuery = ""
        isHidden = true
    }

    /// Programmatic search submission helper (used by UI and unit tests).
    public func submitSearch(_ query: String, forward: Bool = true, findNext: Bool = false) {
        searchField.stringValue = query
        lastCommittedQuery = query
        delegate?.findBar(self, didSearch: query, forward: forward, findNext: findNext)
    }

    public func triggerFindNext() {
        let query = searchField.stringValue
        guard !query.isEmpty else { return }
        let isNext = (query == lastCommittedQuery)
        lastCommittedQuery = query
        delegate?.findBar(self, didSearch: query, forward: true, findNext: isNext)
    }

    public func triggerFindPrevious() {
        let query = searchField.stringValue
        guard !query.isEmpty else { return }
        let isNext = (query == lastCommittedQuery)
        lastCommittedQuery = query
        delegate?.findBar(self, didSearch: query, forward: false, findNext: isNext)
    }

    // MARK: - NSTextFieldDelegate

    public func controlTextDidChange(_ obj: Notification) {
        let query = searchField.stringValue
        lastCommittedQuery = query
        delegate?.findBar(self, didSearch: query, forward: true, findNext: false)
    }

    public func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if commandSelector == #selector(NSResponder.insertNewline(_:)) {
            let shiftPressed = NSApp.currentEvent?.modifierFlags.contains(.shift) ?? false
            if shiftPressed {
                triggerFindPrevious()
            } else {
                triggerFindNext()
            }
            return true
        }
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            delegate?.findBarDidRequestClose(self)
            return true
        }
        return false
    }

    // MARK: - Actions

    @objc private func handleFindPrevious() {
        triggerFindPrevious()
    }

    @objc private func handleFindNext() {
        triggerFindNext()
    }

    @objc private func handleClose() {
        delegate?.findBarDidRequestClose(self)
    }
}

@MainActor
private final class FindBarTextField: NSTextField {
    var onEscapePressed: (() -> Void)?

    override func cancelOperation(_ sender: Any?) {
        onEscapePressed?()
    }
}
