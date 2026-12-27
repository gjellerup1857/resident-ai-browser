import AppKit
import PrismCoreBindings

@MainActor
public protocol UnifiedToolbarViewDelegate: AnyObject {
    func toolbarDidRequestBack(_ toolbar: UnifiedToolbarView)
    func toolbarDidRequestForward(_ toolbar: UnifiedToolbarView)
    func toolbarDidRequestReload(_ toolbar: UnifiedToolbarView)
    func toolbar(_ toolbar: UnifiedToolbarView, didSubmitAddressInput input: String)
    func toolbar(_ toolbar: UnifiedToolbarView, didClickShieldsButton anchorView: NSView)
    func toolbarDidClickGuardRelaxedBadge(_ toolbar: UnifiedToolbarView)
    func toolbarDidClickSettingsButton(_ toolbar: UnifiedToolbarView)
    func toolbarDidTriggerEmergencyCancel(_ toolbar: UnifiedToolbarView)
}

/// Native AppKit unified titlebar toolbar with `NSVisualEffectView`, smart address bar,
/// Prism Shields popover button with live counter, and persistent `GUARD RELAXED` badge.
@MainActor
public final class UnifiedToolbarView: NSView, NSTextFieldDelegate {
    public weak var delegate: UnifiedToolbarViewDelegate?

    private let backgroundEffect = NSVisualEffectView()
    private let backButton = NSButton()
    private let forwardButton = NSButton()
    private let reloadButton = NSButton()

    private let addressContainer = NSView()
    private let securityIconView = NSImageView()
    private let addressField = AddressBarTextField()
    private let shieldsButton = NSButton()

    private let guardRelaxedButton = NSButton()
    private let settingsButton = NSButton()
    private let bottomSeparator = NSBox()
    private var guardRelaxedState = false

    public var addressText: String {
        get { addressField.stringValue }
        set { addressField.stringValue = newValue }
    }

    public var isGuardRelaxedBadgeVisible: Bool {
        !guardRelaxedButton.isHidden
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

        configureNavButton(backButton, symbol: "chevron.left", tooltip: "Back (⌘[)", action: #selector(handleBack))
        configureNavButton(forwardButton, symbol: "chevron.right", tooltip: "Forward (⌘])", action: #selector(handleForward))
        configureNavButton(reloadButton, symbol: "arrow.clockwise", tooltip: "Reload (⌘R)", action: #selector(handleReload))

        addressContainer.wantsLayer = true
        addressContainer.layer?.cornerRadius = 8
        addressContainer.layer?.backgroundColor = NSColor.controlBackgroundColor.withAlphaComponent(0.75).cgColor
        addressContainer.layer?.borderWidth = 0.75
        addressContainer.layer?.borderColor = NSColor.separatorColor.cgColor
        addressContainer.translatesAutoresizingMaskIntoConstraints = false

        securityIconView.image = NSImage(systemSymbolName: "lock.fill", accessibilityDescription: "Connection Security")
        securityIconView.contentTintColor = .secondaryLabelColor
        securityIconView.translatesAutoresizingMaskIntoConstraints = false

        addressField.isBordered = false
        addressField.drawsBackground = false
        addressField.focusRingType = .none
        addressField.font = .systemFont(ofSize: 13)
        addressField.placeholderString = "Search or enter website name"
        addressField.lineBreakMode = .byTruncatingTail
        addressField.usesSingleLineMode = true
        addressField.delegate = self
        addressField.translatesAutoresizingMaskIntoConstraints = false
        addressField.setAccessibilityIdentifier("prism.addressBar")
        addressField.onEscapePressed = { [weak self] in
            guard let self else { return }
            self.delegate?.toolbarDidTriggerEmergencyCancel(self)
        }

        shieldsButton.isBordered = false
        shieldsButton.imagePosition = .imageLeading
        shieldsButton.font = .monospacedDigitSystemFont(ofSize: 11, weight: .semibold)
        shieldsButton.target = self
        shieldsButton.action = #selector(handleShieldsClicked)
        shieldsButton.toolTip = "Prism Shields"
        shieldsButton.translatesAutoresizingMaskIntoConstraints = false
        shieldsButton.setAccessibilityIdentifier("prism.shieldsButton")
        updateShieldsButtonAppearance()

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

        configureNavButton(settingsButton, symbol: "gearshape", tooltip: "Settings (⌘,)", action: #selector(handleSettingsClicked))

        bottomSeparator.boxType = .separator
        bottomSeparator.translatesAutoresizingMaskIntoConstraints = false

        addressContainer.addSubview(securityIconView)
        addressContainer.addSubview(addressField)
        addressContainer.addSubview(shieldsButton)

        backgroundEffect.addSubview(backButton)
        backgroundEffect.addSubview(forwardButton)
        backgroundEffect.addSubview(reloadButton)
        backgroundEffect.addSubview(addressContainer)
        backgroundEffect.addSubview(guardRelaxedButton)
        backgroundEffect.addSubview(settingsButton)
        backgroundEffect.addSubview(bottomSeparator)

        // Reserve 78pt on the leading edge for native macOS unified titlebar traffic lights.
        NSLayoutConstraint.activate([
            backgroundEffect.leadingAnchor.constraint(equalTo: leadingAnchor),
            backgroundEffect.trailingAnchor.constraint(equalTo: trailingAnchor),
            backgroundEffect.topAnchor.constraint(equalTo: topAnchor),
            backgroundEffect.bottomAnchor.constraint(equalTo: bottomAnchor),

            backButton.leadingAnchor.constraint(equalTo: backgroundEffect.leadingAnchor, constant: 78),
            backButton.centerYAnchor.constraint(equalTo: backgroundEffect.centerYAnchor),
            backButton.widthAnchor.constraint(equalToConstant: 26),
            backButton.heightAnchor.constraint(equalToConstant: 26),

            forwardButton.leadingAnchor.constraint(equalTo: backButton.trailingAnchor, constant: 2),
            forwardButton.centerYAnchor.constraint(equalTo: backgroundEffect.centerYAnchor),
            forwardButton.widthAnchor.constraint(equalToConstant: 26),
            forwardButton.heightAnchor.constraint(equalToConstant: 26),

            reloadButton.leadingAnchor.constraint(equalTo: forwardButton.trailingAnchor, constant: 4),
            reloadButton.centerYAnchor.constraint(equalTo: backgroundEffect.centerYAnchor),
            reloadButton.widthAnchor.constraint(equalToConstant: 26),
            reloadButton.heightAnchor.constraint(equalToConstant: 26),

            addressContainer.leadingAnchor.constraint(equalTo: reloadButton.trailingAnchor, constant: 10),
            addressContainer.centerYAnchor.constraint(equalTo: backgroundEffect.centerYAnchor),
            addressContainer.heightAnchor.constraint(equalToConstant: 28),
            addressContainer.trailingAnchor.constraint(lessThanOrEqualTo: guardRelaxedButton.leadingAnchor, constant: -8),

            securityIconView.leadingAnchor.constraint(equalTo: addressContainer.leadingAnchor, constant: 8),
            securityIconView.centerYAnchor.constraint(equalTo: addressContainer.centerYAnchor),
            securityIconView.widthAnchor.constraint(equalToConstant: 13),
            securityIconView.heightAnchor.constraint(equalToConstant: 13),

            addressField.leadingAnchor.constraint(equalTo: securityIconView.trailingAnchor, constant: 6),
            addressField.centerYAnchor.constraint(equalTo: addressContainer.centerYAnchor),
            addressField.trailingAnchor.constraint(equalTo: shieldsButton.leadingAnchor, constant: -6),

            shieldsButton.trailingAnchor.constraint(equalTo: addressContainer.trailingAnchor, constant: -6),
            shieldsButton.centerYAnchor.constraint(equalTo: addressContainer.centerYAnchor),
            shieldsButton.heightAnchor.constraint(equalToConstant: 22),

            guardRelaxedButton.trailingAnchor.constraint(equalTo: settingsButton.leadingAnchor, constant: -8),
            guardRelaxedButton.centerYAnchor.constraint(equalTo: backgroundEffect.centerYAnchor),
            guardRelaxedButton.heightAnchor.constraint(equalToConstant: 22),
            guardRelaxedButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 118),

            settingsButton.trailingAnchor.constraint(equalTo: backgroundEffect.trailingAnchor, constant: -10),
            settingsButton.centerYAnchor.constraint(equalTo: backgroundEffect.centerYAnchor),
            settingsButton.widthAnchor.constraint(equalToConstant: 26),
            settingsButton.heightAnchor.constraint(equalToConstant: 26),

            bottomSeparator.leadingAnchor.constraint(equalTo: backgroundEffect.leadingAnchor),
            bottomSeparator.trailingAnchor.constraint(equalTo: backgroundEffect.trailingAnchor),
            bottomSeparator.bottomAnchor.constraint(equalTo: backgroundEffect.bottomAnchor),
            bottomSeparator.heightAnchor.constraint(equalToConstant: 1),
        ])

        // Allow address bar to stretch cleanly across the center of the unified titlebar.
        let stretchConstraint = addressContainer.trailingAnchor.constraint(equalTo: guardRelaxedButton.leadingAnchor, constant: -8)
        stretchConstraint.priority = .defaultHigh
        stretchConstraint.isActive = true
    }

    private func configureNavButton(_ button: NSButton, symbol: String, tooltip: String, action: Selector) {
        button.isBordered = false
        button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: tooltip)
        button.toolTip = tooltip
        button.target = self
        button.action = action
        button.translatesAutoresizingMaskIntoConstraints = false
    }

    public func updateNavigationState(
        url: String,
        canGoBack: Bool,
        canGoForward: Bool,
        isLoading: Bool,
        blockedCount: Int,
        shieldMode: ShieldMode
    ) {
        backButton.isEnabled = canGoBack
        forwardButton.isEnabled = canGoForward
        reloadButton.image = NSImage(
            systemSymbolName: isLoading ? "xmark" : "arrow.clockwise",
            accessibilityDescription: isLoading ? "Stop" : "Reload"
        )

        if window?.firstResponder !== addressField.currentEditor() {
            addressField.stringValue = url
        }

        let isSecure = AddressBarInputResolver.isSecureTransport(url)
        securityIconView.image = NSImage(
            systemSymbolName: isSecure ? "lock.fill" : "globe",
            accessibilityDescription: isSecure ? "HTTPS Secure" : "Non-HTTPS"
        )
        securityIconView.contentTintColor = isSecure ? .systemGreen : .secondaryLabelColor

        displayedShieldBlockedCount = blockedCount
        displayedShieldMode = shieldMode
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
                // Guard against rapid toggle race: only hide if still non-relaxed when animation ends.
                guard !self.guardRelaxedState else { return }
                self.guardRelaxedButton.isHidden = true
            })
        }
    }

    public func focusAddressBar() {
        window?.makeFirstResponder(addressField)
        addressField.selectText(nil)
    }

    private func updateShieldsButtonAppearance() {
        let symbolName: String
        let tintColor: NSColor
        switch displayedShieldMode {
        case .standard:
            symbolName = "shield.lefthalf.filled"
            tintColor = .controlAccentColor
        case .aggressive:
            symbolName = "checkmark.shield.fill"
            tintColor = .systemPurple
        case .paused:
            symbolName = "shield.slash"
            tintColor = .secondaryLabelColor
        }

        shieldsButton.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: "Prism Shields")
        shieldsButton.contentTintColor = tintColor
        shieldsButton.title = displayedShieldBlockedCount > 0 ? " \(displayedShieldBlockedCount)" : ""
    }

    // MARK: - NSTextFieldDelegate

    public func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if commandSelector == #selector(NSResponder.insertNewline(_:)) {
            delegate?.toolbar(self, didSubmitAddressInput: addressField.stringValue)
            return true
        }
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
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

    @objc private func handleReload() {
        delegate?.toolbarDidRequestReload(self)
    }

    @objc private func handleShieldsClicked() {
        delegate?.toolbar(self, didClickShieldsButton: shieldsButton)
    }

    @objc private func handleGuardRelaxedClicked() {
        delegate?.toolbarDidClickGuardRelaxedBadge(self)
    }

    @objc private func handleSettingsClicked() {
        delegate?.toolbarDidClickSettingsButton(self)
    }
}

@MainActor
private final class AddressBarTextField: NSTextField {
    var onEscapePressed: (() -> Void)?

    override func cancelOperation(_ sender: Any?) {
        onEscapePressed?()
        super.cancelOperation(sender)
    }
}
