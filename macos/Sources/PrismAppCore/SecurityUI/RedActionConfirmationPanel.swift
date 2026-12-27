import AppKit
import PrismCoreBindings

/// Deterministic outcome recorded by `RedActionConfirmationPanel` and
/// `RedActionConfirmationPresenter`. Only `.approvedByUser` permits execution;
/// every other outcome is strictly fail-closed (`false`).
public enum RedActionDecision: String, Sendable, Equatable {
    case approvedByUser
    case deniedByUser
    case cancelledByEscape
    case closedWindow
    case timedOut
    case failClosedError

    /// Strict fail-closed policy: only an explicit human click on "允許本次操作" returns `true`.
    public var isApproved: Bool {
        self == .approvedByUser
    }
}

/// Pure native Swift 6 + AppKit unforgeable Red-Tier confirmation `NSPanel`.
///
/// Security Invariants:
/// - Rendered strictly via native AppKit `NSPanel` at `.modalPanel` level with
///   `isFloatingPanel = true`, `hidesOnDeactivate = false`, `becomesKeyOnlyIfNeeded = false`,
///   and `collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]`.
///   No webpage, iframe, overlay, or CEF `WebContents` can cover, mimic, or spoof it.
/// - Displays every field of `RedActionPrompt` (`targetDomain`, `actionSummary`,
///   `elementLabel`, `sourceOrigin`, `promptId`) plus a prominent crimson banner
///   whenever `isCrossOriginTaint == true`.
/// - Anti-misclick defaults: BOTH the default key (`Return` / `Enter`) and `Esc` / `Cmd+.`
///   are bound to "拒絕並中止" (Deny / Cancel). Closing the panel also denies (`false`).
///   Only an explicit click on "允許本次操作" resolves `.approvedByUser` (`true`).
@MainActor
public final class RedActionConfirmationPanel: NSPanel, NSWindowDelegate {
    public static let taintBannerText =
        "偵測到跨站／跨面板敏感資料流動（Cross-Origin / Cross-Pane Taint）"
    public static let denyButtonTitle = "拒絕並中止"
    public static let allowButtonTitle = "允許本次操作"

    public let prompt: RedActionPrompt

    // Exposed read-only native AppKit subviews for inspection & verification tests.
    public let taintBannerView = NSView()
    public let taintBannerLabel = NSTextField(labelWithString: RedActionConfirmationPanel.taintBannerText)
    public let titleLabel = NSTextField(labelWithString: "需要確認高風險操作")
    public let subtitleLabel = NSTextField(wrappingLabelWithString: "此為 Project Prism 原生 macOS 安全視窗，任何網頁都無法偽造或覆蓋。預設操作為拒絕。")

    public let targetDomainValueLabel = NSTextField(wrappingLabelWithString: "")
    public let actionSummaryValueLabel = NSTextField(wrappingLabelWithString: "")
    public let elementLabelValueLabel = NSTextField(wrappingLabelWithString: "")
    public let sourceOriginValueLabel = NSTextField(wrappingLabelWithString: "")
    public let promptIdValueLabel = NSTextField(wrappingLabelWithString: "")

    public let denyButton: NSButton
    public let allowButton: NSButton

    /// Invoked once when the panel reaches its final immutable decision.
    public var onDecision: ((RedActionDecision) -> Void)?

    /// Final immutable decision once resolved; subsequent events cannot overwrite it.
    public private(set) var resolvedDecision: RedActionDecision?

    /// Set to `true` while driven by `NSApplication.shared.runModal(for:)`.
    internal var isModalLoopActive = false

    public var isTaintBannerVisible: Bool {
        !taintBannerView.isHidden
    }

    /// Verifies that all non-negotiable AppKit unforgeable panel attributes remain locked.
    public var hasUnforgeablePanelAttributes: Bool {
        level == .modalPanel
            && isFloatingPanel
            && !hidesOnDeactivate
            && !becomesKeyOnlyIfNeeded
            && collectionBehavior.contains(.moveToActiveSpace)
            && collectionBehavior.contains(.fullScreenAuxiliary)
    }

    public override var canBecomeKey: Bool { true }
    public override var canBecomeMain: Bool { false }

    public init(prompt: RedActionPrompt) {
        self.prompt = prompt
        self.denyButton = NSButton(
            title: Self.denyButtonTitle,
            target: nil,
            action: nil
        )
        self.allowButton = NSButton(
            title: Self.allowButtonTitle,
            target: nil,
            action: nil
        )

        let initialRect = NSRect(x: 0, y: 0, width: 540, height: prompt.isCrossOriginTaint ? 420 : 368)
        super.init(
            contentRect: initialRect,
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )

        configureUnforgeableWindowAttributes()
        configureContentHierarchy()
        populatePromptFields()
    }

    private func configureUnforgeableWindowAttributes() {
        // Non-negotiable AppKit security window locks:
        // IMPORTANT: `isFloatingPanel = true` internally resets `level` to `.floating` (3) in AppKit,
        // so `isFloatingPanel = true` MUST be set BEFORE locking `level = .modalPanel` (8).
        isFloatingPanel = true
        level = .modalPanel
        hidesOnDeactivate = false
        becomesKeyOnlyIfNeeded = false
        collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        isReleasedWhenClosed = false
        isMovableByWindowBackground = false
        title = "Project Prism — 高風險操作確認"
        delegate = self
    }

    private func configureContentHierarchy() {
        let rootView = NSView(frame: contentRect(forFrameRect: frame))
        rootView.wantsLayer = true
        rootView.layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
        contentView = rootView

        let mainStack = NSStackView()
        mainStack.orientation = .vertical
        mainStack.alignment = .leading
        mainStack.spacing = 12
        mainStack.translatesAutoresizingMaskIntoConstraints = false
        rootView.addSubview(mainStack)

        NSLayoutConstraint.activate([
            mainStack.leadingAnchor.constraint(equalTo: rootView.leadingAnchor, constant: 20),
            mainStack.trailingAnchor.constraint(equalTo: rootView.trailingAnchor, constant: -20),
            mainStack.topAnchor.constraint(equalTo: rootView.topAnchor, constant: 18),
            mainStack.bottomAnchor.constraint(equalTo: rootView.bottomAnchor, constant: -18),
        ])

        // 1. Prominent crimson Cross-Origin / Cross-Pane Taint banner (visible iff isCrossOriginTaint)
        taintBannerView.wantsLayer = true
        taintBannerView.layer?.backgroundColor = NSColor(
            calibratedRed: 0.72,
            green: 0.08,
            blue: 0.12,
            alpha: 1.0
        ).cgColor
        taintBannerView.layer?.cornerRadius = 8
        taintBannerView.translatesAutoresizingMaskIntoConstraints = false

        taintBannerLabel.font = NSFont.systemFont(ofSize: 13, weight: .bold)
        taintBannerLabel.textColor = .white
        taintBannerLabel.lineBreakMode = .byWordWrapping
        taintBannerLabel.maximumNumberOfLines = 2
        taintBannerLabel.translatesAutoresizingMaskIntoConstraints = false
        taintBannerView.addSubview(taintBannerLabel)

        NSLayoutConstraint.activate([
            taintBannerLabel.leadingAnchor.constraint(equalTo: taintBannerView.leadingAnchor, constant: 12),
            taintBannerLabel.trailingAnchor.constraint(equalTo: taintBannerView.trailingAnchor, constant: -12),
            taintBannerLabel.topAnchor.constraint(equalTo: taintBannerView.topAnchor, constant: 9),
            taintBannerLabel.bottomAnchor.constraint(equalTo: taintBannerView.bottomAnchor, constant: -9),
        ])

        taintBannerView.isHidden = !prompt.isCrossOriginTaint
        mainStack.addArrangedSubview(taintBannerView)
        taintBannerView.widthAnchor.constraint(equalTo: mainStack.widthAnchor).isActive = true

        // 2. Native shield header
        let headerStack = NSStackView()
        headerStack.orientation = .horizontal
        headerStack.alignment = .centerY
        headerStack.spacing = 10

        let iconView = NSImageView()
        if let symbol = NSImage(
            systemSymbolName: prompt.isCrossOriginTaint ? "exclamationmark.shield.fill" : "hand.raised.fill",
            accessibilityDescription: "Red-Tier Security Warning"
        ) {
            let symbolConfig = NSImage.SymbolConfiguration(pointSize: 24, weight: .semibold)
            iconView.image = symbol.withSymbolConfiguration(symbolConfig)
            iconView.contentTintColor = .systemRed
        }
        iconView.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            iconView.widthAnchor.constraint(equalToConstant: 28),
            iconView.heightAnchor.constraint(equalToConstant: 28),
        ])

        let headerTextStack = NSStackView()
        headerTextStack.orientation = .vertical
        headerTextStack.alignment = .leading
        headerTextStack.spacing = 3

        titleLabel.font = NSFont.systemFont(ofSize: 16, weight: .bold)
        titleLabel.textColor = .labelColor
        subtitleLabel.font = NSFont.systemFont(ofSize: 12, weight: .regular)
        subtitleLabel.textColor = .secondaryLabelColor
        subtitleLabel.maximumNumberOfLines = 2

        headerTextStack.addArrangedSubview(titleLabel)
        headerTextStack.addArrangedSubview(subtitleLabel)
        headerStack.addArrangedSubview(iconView)
        headerStack.addArrangedSubview(headerTextStack)

        mainStack.addArrangedSubview(headerStack)
        headerStack.widthAnchor.constraint(equalTo: mainStack.widthAnchor).isActive = true

        // 3. Structured RedActionPrompt metadata card
        let detailsCard = NSView()
        detailsCard.wantsLayer = true
        detailsCard.layer?.backgroundColor = NSColor.controlBackgroundColor.cgColor
        detailsCard.layer?.borderColor = NSColor.separatorColor.cgColor
        detailsCard.layer?.borderWidth = 1
        detailsCard.layer?.cornerRadius = 8
        detailsCard.translatesAutoresizingMaskIntoConstraints = false

        let detailsStack = NSStackView()
        detailsStack.orientation = .vertical
        detailsStack.alignment = .leading
        detailsStack.spacing = 8
        detailsStack.translatesAutoresizingMaskIntoConstraints = false
        detailsCard.addSubview(detailsStack)

        NSLayoutConstraint.activate([
            detailsStack.leadingAnchor.constraint(equalTo: detailsCard.leadingAnchor, constant: 12),
            detailsStack.trailingAnchor.constraint(equalTo: detailsCard.trailingAnchor, constant: -12),
            detailsStack.topAnchor.constraint(equalTo: detailsCard.topAnchor, constant: 12),
            detailsStack.bottomAnchor.constraint(equalTo: detailsCard.bottomAnchor, constant: -12),
        ])

        configureValueLabel(targetDomainValueLabel, font: .systemFont(ofSize: 13, weight: .semibold))
        configureValueLabel(actionSummaryValueLabel, font: .systemFont(ofSize: 13, weight: .regular))
        configureValueLabel(elementLabelValueLabel, font: .systemFont(ofSize: 13, weight: .medium))
        configureValueLabel(sourceOriginValueLabel, font: .systemFont(ofSize: 12, weight: .regular))
        configureValueLabel(promptIdValueLabel, font: .monospacedSystemFont(ofSize: 11, weight: .regular))

        let rows: [(String, NSTextField)] = [
            ("目標網域", targetDomainValueLabel),
            ("操作摘要", actionSummaryValueLabel),
            ("目標元素", elementLabelValueLabel),
            ("來源 Origin", sourceOriginValueLabel),
            ("確認代碼", promptIdValueLabel),
        ]

        for (caption, valueLabel) in rows {
            let rowView = makeFieldRow(caption: caption, valueLabel: valueLabel)
            detailsStack.addArrangedSubview(rowView)
            rowView.widthAnchor.constraint(equalTo: detailsStack.widthAnchor).isActive = true
        }

        mainStack.addArrangedSubview(detailsCard)
        detailsCard.widthAnchor.constraint(equalTo: mainStack.widthAnchor).isActive = true

        // 4. Anti-misclick action buttons: Return & Esc -> Deny; Allow has NO keyEquivalent.
        denyButton.target = self
        denyButton.action = #selector(denyButtonClicked(_:))
        denyButton.bezelStyle = .rounded
        denyButton.keyEquivalent = "\r"
        denyButton.contentTintColor = .controlAccentColor
        denyButton.setAccessibilityIdentifier("prism.redpanel.deny")

        allowButton.target = self
        allowButton.action = #selector(allowButtonClicked(_:))
        allowButton.bezelStyle = .rounded
        allowButton.keyEquivalent = ""
        allowButton.contentTintColor = .systemRed
        allowButton.setAccessibilityIdentifier("prism.redpanel.allow")

        let buttonBar = NSStackView()
        buttonBar.orientation = .horizontal
        buttonBar.alignment = .centerY
        buttonBar.spacing = 10

        let hintLabel = NSTextField(labelWithString: "按 Return 或 Esc 將立即拒絕並中止")
        hintLabel.font = NSFont.systemFont(ofSize: 11, weight: .regular)
        hintLabel.textColor = .tertiaryLabelColor

        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

        buttonBar.addArrangedSubview(hintLabel)
        buttonBar.addArrangedSubview(spacer)
        buttonBar.addArrangedSubview(allowButton)
        buttonBar.addArrangedSubview(denyButton)

        mainStack.addArrangedSubview(buttonBar)
        buttonBar.widthAnchor.constraint(equalTo: mainStack.widthAnchor).isActive = true

        initialFirstResponder = denyButton
        makeFirstResponder(denyButton)
    }

    private func configureValueLabel(_ label: NSTextField, font: NSFont) {
        label.font = font
        label.textColor = .labelColor
        label.isEditable = false
        label.isSelectable = true
        label.isBezeled = false
        label.drawsBackground = false
        label.lineBreakMode = .byWordWrapping
        label.maximumNumberOfLines = 3
    }

    private func makeFieldRow(caption: String, valueLabel: NSTextField) -> NSStackView {
        let row = NSStackView()
        row.orientation = .horizontal
        row.alignment = .firstBaseline
        row.spacing = 10

        let keyLabel = NSTextField(labelWithString: "\(caption)：")
        keyLabel.font = NSFont.systemFont(ofSize: 12, weight: .semibold)
        keyLabel.textColor = .secondaryLabelColor
        keyLabel.alignment = .right
        keyLabel.translatesAutoresizingMaskIntoConstraints = false
        keyLabel.widthAnchor.constraint(equalToConstant: 88).isActive = true

        valueLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        row.addArrangedSubview(keyLabel)
        row.addArrangedSubview(valueLabel)
        return row
    }

    private func populatePromptFields() {
        targetDomainValueLabel.stringValue = prompt.targetDomain
        actionSummaryValueLabel.stringValue = prompt.actionSummary
        elementLabelValueLabel.stringValue = prompt.elementLabel ?? "（未提供元素標籤）"
        sourceOriginValueLabel.stringValue = prompt.sourceOrigin ?? "（同源／無外部來源）"
        promptIdValueLabel.stringValue = prompt.promptId
        taintBannerView.isHidden = !prompt.isCrossOriginTaint
    }

    // MARK: - User Actions & Fail-Closed Keyboard / Window Overrides

    @objc private func denyButtonClicked(_ sender: Any?) {
        resolve(decision: .deniedByUser)
    }

    @objc private func allowButtonClicked(_ sender: Any?) {
        resolve(decision: .approvedByUser)
    }

    /// Standard AppKit Esc / Cancel responder action: always denies and aborts.
    public override func cancelOperation(_ sender: Any?) {
        resolve(decision: .cancelledByEscape)
    }

    public override func keyDown(with event: NSEvent) {
        if isEscapeOrCommandPeriod(event) {
            resolve(decision: .cancelledByEscape)
            return
        }
        if isReturnOrEnter(event) {
            denyButton.performClick(self)
            return
        }
        super.keyDown(with: event)
    }

    public override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if isEscapeOrCommandPeriod(event) {
            resolve(decision: .cancelledByEscape)
            return true
        }
        if isReturnOrEnter(event) {
            denyButton.performClick(self)
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    private func isEscapeOrCommandPeriod(_ event: NSEvent) -> Bool {
        if event.keyCode == 53 || event.charactersIgnoringModifiers == "\u{1b}" {
            return true
        }
        if event.modifierFlags.contains(.command), event.charactersIgnoringModifiers == "." {
            return true
        }
        return false
    }

    private func isReturnOrEnter(_ event: NSEvent) -> Bool {
        event.keyCode == 36
            || event.keyCode == 76
            || event.charactersIgnoringModifiers == "\r"
            || event.charactersIgnoringModifiers == "\u{03}"
    }

    /// Closing the window via titlebar button or programmatic `close()` MUST fail-closed.
    public func windowWillClose(_ notification: Notification) {
        resolve(decision: .closedWindow, shouldCloseWindow: false)
    }

    /// Programmatically simulates clicking the titlebar close button (useful in automated tests).
    public func simulateUserWindowClose() {
        close()
        // In headless AppKit runs where the window was never ordered front, AppKit may skip
        // firing `windowWillClose`; guarantee deterministic fail-closed resolution regardless.
        resolve(decision: .closedWindow, shouldCloseWindow: false)
    }

    /// Invoked by `RedActionConfirmationPresenter` when the fail-closed timeout expires.
    public func triggerTimeout() {
        resolve(decision: .timedOut)
    }

    private func resolve(decision: RedActionDecision, shouldCloseWindow: Bool = true) {
        guard resolvedDecision == nil else {
            return
        }
        resolvedDecision = decision

        if isModalLoopActive {
            isModalLoopActive = false
            NSApplication.shared.stopModal(withCode: decision.isApproved ? .OK : .cancel)
        }

        if shouldCloseWindow {
            orderOut(nil)
            close()
        }

        let callback = onDecision
        onDecision = nil
        callback?(decision)
    }
}
