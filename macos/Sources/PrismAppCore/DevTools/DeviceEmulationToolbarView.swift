import AppKit

// MARK: - Native NSMenu Action Target (Retained Synchronously During popUp)

@MainActor
private final class DeviceToolbarMenuTarget: NSObject {
    private let handler: @MainActor () -> Void

    init(handler: @escaping @MainActor () -> Void) {
        self.handler = handler
    }

    @objc func invoke(_ sender: NSMenuItem) {
        handler()
    }
}

// MARK: - Compact Native Dropdown Button

@MainActor
private final class DeviceToolbarDropdownButton: NSButton {
    private var isHovered: Bool = false
    private var trackingAreaRef: NSTrackingArea?
    private(set) var labelText: String = ""

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        isBordered = false
        bezelStyle = .regularSquare
        imagePosition = .imageTrailing
        alignment = .left
        lineBreakMode = .byTruncatingTail
        font = .systemFont(ofSize: 11.5, weight: .medium)
        wantsLayer = true
        layer?.cornerRadius = 5
        translatesAutoresizingMaskIntoConstraints = false
        setContentHuggingPriority(.defaultHigh, for: .horizontal)
        setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override var intrinsicContentSize: NSSize {
        let base = super.intrinsicContentSize
        return NSSize(width: base.width + 12, height: 24)
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow == nil, let existing = trackingAreaRef {
            removeTrackingArea(existing)
            trackingAreaRef = nil
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingAreaRef {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingAreaRef = area
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        isHovered = true
        refreshAppearance()
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        isHovered = false
        refreshAppearance()
    }

    func setLabelText(_ text: String) {
        labelText = text
        title = text
        refreshAppearance()
        invalidateIntrinsicContentSize()
    }

    func refreshAppearance() {
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let titleColor = isDark
            ? NSColor(srgbRed: 0xE8 / 255.0, green: 0xEA / 255.0, blue: 0xED / 255.0, alpha: 1.0)
            : NSColor(srgbRed: 0x20 / 255.0, green: 0x21 / 255.0, blue: 0x24 / 255.0, alpha: 1.0)
        let hoverBg = isDark
            ? NSColor.white.withAlphaComponent(0.08)
            : NSColor.black.withAlphaComponent(0.06)

        contentTintColor = titleColor
        attributedTitle = NSAttributedString(
            string: labelText,
            attributes: [
                .font: NSFont.systemFont(ofSize: 11.5, weight: .medium),
                .foregroundColor: titleColor,
            ]
        )
        layer?.backgroundColor = isHovered ? hoverBg.cgColor : NSColor.clear.cgColor
    }
}

// MARK: - Numeric Dimension Field

@MainActor
private final class DeviceDimensionTextField: NSTextField {
    var onEscapePressed: (() -> Void)?

    override func cancelOperation(_ sender: Any?) {
        onEscapePressed?()
    }
}

// MARK: - DeviceEmulationToolbarView (34pt Pure AppKit Toolbar)

/// Pure native AppKit DevTools Responsive Device Toolbar (`34pt` height).
///
/// Replicates Chromium/Brave's top-left responsive device controls:
/// `Dimensions: [Device ▾]` | `[W] × [H]` | `[Zoom ▾]` | `[Throttling ▾]` | `[Rotate]` | `[Close]`
///
/// Designed with low horizontal compression resistance so narrowing the left canvas when
/// docked DevTools is resized never expands the parent `NSWindow`.
@MainActor
public final class DeviceEmulationToolbarView: NSView, NSTextFieldDelegate {
    public static let toolbarHeight: CGFloat = 34

    public private(set) var state: DeviceEmulationState
    public var onEmulationStateChanged: ((DeviceEmulationState) -> Void)?
    public var onCloseRequested: (() -> Void)?

    private var displayedEffectiveScale: CGFloat?

    // UI Controls
    private let contentStack = NSStackView()
    private let dimensionsPrefixLabel = NSTextField(labelWithString: "Dimensions:")
    private let presetButton = DeviceToolbarDropdownButton()
    private let widthField = DeviceDimensionTextField()
    private let multiplyLabel = NSTextField(labelWithString: "×")
    private let heightField = DeviceDimensionTextField()
    private let zoomButton = DeviceToolbarDropdownButton()
    private let networkButton = DeviceToolbarDropdownButton()
    private let rotateButton = NSButton()
    private let closeButton = NSButton()
    private let bottomSeparator = NSView()
    private var verticalDividers: [NSView] = []

    // MARK: Inspection Properties (UI & Unit Tests)

    public var presetButtonTitle: String { presetButton.labelText }
    public var widthFieldText: String { widthField.stringValue }
    public var heightFieldText: String { heightField.stringValue }
    public var zoomButtonTitle: String { zoomButton.labelText }
    public var networkButtonTitle: String { networkButton.labelText }

    // MARK: Lifecycle

    public init(
        initialState: DeviceEmulationState = .defaultState,
        frame frameRect: NSRect = NSRect(x: 0, y: 0, width: 640, height: DeviceEmulationToolbarView.toolbarHeight)
    ) {
        self.state = initialState
        super.init(frame: frameRect)
        setupHierarchy()
        syncControlsFromState()
        applyTheme()
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    public override var wantsUpdateLayer: Bool { true }
    public override var isOpaque: Bool { true }

    public override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: Self.toolbarHeight)
    }

    public override func updateLayer() {
        applyTheme()
    }

    public override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyTheme()
    }

    // MARK: Setup

    private func setupHierarchy() {
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.masksToBounds = true
        setContentHuggingPriority(.defaultLow, for: .horizontal)
        setContentCompressionResistancePriority(.init(rawValue: 1), for: .horizontal)
        setContentHuggingPriority(.required, for: .vertical)
        setContentCompressionResistancePriority(.required, for: .vertical)

        // Prefix label: "Dimensions:"
        dimensionsPrefixLabel.font = .systemFont(ofSize: 11.5, weight: .regular)
        dimensionsPrefixLabel.lineBreakMode = .byTruncatingTail
        dimensionsPrefixLabel.translatesAutoresizingMaskIntoConstraints = false
        dimensionsPrefixLabel.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        dimensionsPrefixLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        // Dropdown buttons with chevron indicator
        let chevronImage = NSImage(
            systemSymbolName: "chevron.down",
            accessibilityDescription: "Select"
        )?.withSymbolConfiguration(.init(pointSize: 8.5, weight: .semibold))

        configureDropdownButton(
            presetButton,
            chevron: chevronImage,
            tooltip: "選擇裝置機型",
            identifier: "prism.devtools.device.presetButton",
            action: #selector(handlePresetButtonClicked)
        )
        configureDropdownButton(
            zoomButton,
            chevron: chevronImage,
            tooltip: "調整裝置預覽縮放比例",
            identifier: "prism.devtools.device.zoomButton",
            action: #selector(handleZoomButtonClicked)
        )
        configureDropdownButton(
            networkButton,
            chevron: chevronImage,
            tooltip: "網路速度節流模擬",
            identifier: "prism.devtools.device.networkButton",
            action: #selector(handleNetworkButtonClicked)
        )

        // Editable W × H fields
        configureDimensionField(
            widthField,
            placeholder: "375",
            tooltip: "視口寬度 (240–3840)",
            identifier: "prism.devtools.device.widthField"
        )
        configureDimensionField(
            heightField,
            placeholder: "667",
            tooltip: "視口高度 (240–3840)",
            identifier: "prism.devtools.device.heightField"
        )

        multiplyLabel.font = .systemFont(ofSize: 11.5, weight: .regular)
        multiplyLabel.alignment = .center
        multiplyLabel.translatesAutoresizingMaskIntoConstraints = false
        multiplyLabel.setContentHuggingPriority(.required, for: .horizontal)

        // Rotate button (Portrait <-> Landscape)
        configureIconButton(
            rotateButton,
            symbol: "rotate.right",
            tooltip: "旋轉裝置方向 (直向 ↔ 橫向)",
            identifier: "prism.devtools.device.rotateButton",
            action: #selector(handleRotateClicked)
        )

        // Close button (exit Device Mode)
        configureIconButton(
            closeButton,
            symbol: "xmark",
            tooltip: "關閉裝置模擬模式",
            identifier: "prism.devtools.device.closeButton",
            action: #selector(handleCloseClicked)
        )

        // Horizontal group stack (clipped gracefully if container narrows; never widens NSWindow)
        let dimensionsGroup = NSStackView(views: [dimensionsPrefixLabel, presetButton])
        dimensionsGroup.orientation = .horizontal
        dimensionsGroup.alignment = .centerY
        dimensionsGroup.spacing = 4
        dimensionsGroup.translatesAutoresizingMaskIntoConstraints = false
        dimensionsGroup.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let sizeGroup = NSStackView(views: [widthField, multiplyLabel, heightField])
        sizeGroup.orientation = .horizontal
        sizeGroup.alignment = .centerY
        sizeGroup.spacing = 4
        sizeGroup.translatesAutoresizingMaskIntoConstraints = false
        sizeGroup.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let divider1 = makeVerticalDivider()
        let divider2 = makeVerticalDivider()
        let divider3 = makeVerticalDivider()
        verticalDividers = [divider1, divider2, divider3]

        contentStack.orientation = .horizontal
        contentStack.alignment = .centerY
        contentStack.spacing = 6
        contentStack.detachesHiddenViews = true
        contentStack.translatesAutoresizingMaskIntoConstraints = false
        contentStack.setContentHuggingPriority(.defaultLow, for: .horizontal)
        contentStack.setContentCompressionResistancePriority(.init(rawValue: 1), for: .horizontal)

        // Give lower visibility priorities to secondary items so narrow containers clip cleanly without constraints breaking.
        contentStack.addArrangedSubview(dimensionsGroup)
        contentStack.addArrangedSubview(divider1)
        contentStack.addArrangedSubview(sizeGroup)
        contentStack.addArrangedSubview(divider2)
        contentStack.addArrangedSubview(zoomButton)
        contentStack.addArrangedSubview(divider3)
        contentStack.addArrangedSubview(networkButton)
        contentStack.addArrangedSubview(rotateButton)

        contentStack.setVisibilityPriority(.detachOnlyIfNecessary, for: networkButton)
        contentStack.setVisibilityPriority(.detachOnlyIfNecessary, for: divider3)
        contentStack.setVisibilityPriority(.detachOnlyIfNecessary, for: zoomButton)
        contentStack.setVisibilityPriority(.detachOnlyIfNecessary, for: divider2)
        contentStack.setVisibilityPriority(.detachOnlyIfNecessary, for: sizeGroup)
        contentStack.setVisibilityPriority(.detachOnlyIfNecessary, for: divider1)

        bottomSeparator.wantsLayer = true
        bottomSeparator.translatesAutoresizingMaskIntoConstraints = false

        addSubview(contentStack)
        addSubview(closeButton)
        addSubview(bottomSeparator)

        let centerConstraint = contentStack.centerXAnchor.constraint(equalTo: centerXAnchor)
        centerConstraint.priority = .defaultLow

        let widthFieldWidth = widthField.widthAnchor.constraint(equalToConstant: 44)
        widthFieldWidth.priority = .defaultHigh
        let heightFieldWidth = heightField.widthAnchor.constraint(equalToConstant: 44)
        heightFieldWidth.priority = .defaultHigh

        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: Self.toolbarHeight),

            widthFieldWidth,
            widthField.heightAnchor.constraint(equalToConstant: 22),
            heightFieldWidth,
            heightField.heightAnchor.constraint(equalToConstant: 22),

            rotateButton.widthAnchor.constraint(equalToConstant: 24),
            rotateButton.heightAnchor.constraint(equalToConstant: 24),

            closeButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            closeButton.centerYAnchor.constraint(equalTo: centerYAnchor),
            closeButton.widthAnchor.constraint(equalToConstant: 24),
            closeButton.heightAnchor.constraint(equalToConstant: 24),

            contentStack.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 8),
            contentStack.trailingAnchor.constraint(lessThanOrEqualTo: closeButton.leadingAnchor, constant: -6),
            contentStack.centerYAnchor.constraint(equalTo: centerYAnchor),
            centerConstraint,

            bottomSeparator.leadingAnchor.constraint(equalTo: leadingAnchor),
            bottomSeparator.trailingAnchor.constraint(equalTo: trailingAnchor),
            bottomSeparator.bottomAnchor.constraint(equalTo: bottomAnchor),
            bottomSeparator.heightAnchor.constraint(equalToConstant: 1),
        ])

        setAccessibilityIdentifier("prism.devtools.deviceToolbar")
    }

    private func configureDropdownButton(
        _ button: DeviceToolbarDropdownButton,
        chevron: NSImage?,
        tooltip: String,
        identifier: String,
        action: Selector
    ) {
        button.image = chevron
        button.toolTip = tooltip
        button.target = self
        button.action = action
        button.setAccessibilityIdentifier(identifier)
    }

    private func configureDimensionField(
        _ field: DeviceDimensionTextField,
        placeholder: String,
        tooltip: String,
        identifier: String
    ) {
        field.isEditable = true
        field.isSelectable = true
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.alignment = .center
        field.font = .monospacedDigitSystemFont(ofSize: 11.5, weight: .regular)
        field.placeholderString = placeholder
        field.usesSingleLineMode = true
        field.lineBreakMode = .byClipping
        field.toolTip = tooltip
        field.delegate = self
        field.wantsLayer = true
        field.layer?.cornerRadius = 4
        field.layer?.borderWidth = 1
        field.translatesAutoresizingMaskIntoConstraints = false
        field.setAccessibilityIdentifier(identifier)
        field.onEscapePressed = { [weak self] in
            self?.syncControlsFromState()
            self?.window?.makeFirstResponder(nil)
        }
    }

    private func configureIconButton(
        _ button: NSButton,
        symbol: String,
        tooltip: String,
        identifier: String,
        action: Selector
    ) {
        button.isBordered = false
        button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: tooltip)?
            .withSymbolConfiguration(.init(pointSize: 11.5, weight: .medium))
        button.toolTip = tooltip
        button.target = self
        button.action = action
        button.wantsLayer = true
        button.layer?.cornerRadius = 5
        button.translatesAutoresizingMaskIntoConstraints = false
        button.setContentHuggingPriority(.required, for: .horizontal)
        button.setContentCompressionResistancePriority(.required, for: .horizontal)
        button.setAccessibilityIdentifier(identifier)
    }

    private func makeVerticalDivider() -> NSView {
        let view = NSView()
        view.wantsLayer = true
        view.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            view.widthAnchor.constraint(equalToConstant: 1),
            view.heightAnchor.constraint(equalToConstant: 14),
        ])
        return view
    }

    // MARK: Theme Adaptation (Dark / Light)

    private func applyTheme() {
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua

        let barBackground = isDark
            ? NSColor(srgbRed: 0x29 / 255.0, green: 0x2A / 255.0, blue: 0x2D / 255.0, alpha: 1.0)
            : NSColor(srgbRed: 0xF3 / 255.0, green: 0xF3 / 255.0, blue: 0xF3 / 255.0, alpha: 1.0)
        let primaryText = isDark
            ? NSColor(srgbRed: 0xE8 / 255.0, green: 0xEA / 255.0, blue: 0xED / 255.0, alpha: 1.0)
            : NSColor(srgbRed: 0x20 / 255.0, green: 0x21 / 255.0, blue: 0x24 / 255.0, alpha: 1.0)
        let secondaryText = isDark
            ? NSColor(srgbRed: 0x9A / 255.0, green: 0xA0 / 255.0, blue: 0xA6 / 255.0, alpha: 1.0)
            : NSColor(srgbRed: 0x5F / 255.0, green: 0x63 / 255.0, blue: 0x68 / 255.0, alpha: 1.0)
        let fieldBackground = isDark
            ? NSColor(srgbRed: 0x20 / 255.0, green: 0x21 / 255.0, blue: 0x24 / 255.0, alpha: 1.0)
            : NSColor.white
        let separatorColor = isDark
            ? NSColor(srgbRed: 0x3C / 255.0, green: 0x40 / 255.0, blue: 0x43 / 255.0, alpha: 1.0)
            : NSColor(srgbRed: 0xDA / 255.0, green: 0xDC / 255.0, blue: 0xE0 / 255.0, alpha: 1.0)

        layer?.backgroundColor = barBackground.cgColor
        bottomSeparator.layer?.backgroundColor = separatorColor.cgColor
        for divider in verticalDividers {
            divider.layer?.backgroundColor = separatorColor.cgColor
        }

        dimensionsPrefixLabel.textColor = secondaryText
        multiplyLabel.textColor = secondaryText

        for field in [widthField, heightField] {
            field.textColor = primaryText
            field.layer?.backgroundColor = fieldBackground.cgColor
            field.layer?.borderColor = separatorColor.cgColor
        }

        rotateButton.contentTintColor = state.isLandscape ? .controlAccentColor : secondaryText
        closeButton.contentTintColor = secondaryText

        presetButton.refreshAppearance()
        zoomButton.refreshAppearance()
        networkButton.refreshAppearance()
    }

    // MARK: Public State Mutation & Synchronization API

    /// Synchronizes toolbar UI to `newState`, optionally emitting `onEmulationStateChanged`.
    public func applyState(_ newState: DeviceEmulationState, notify: Bool = false) {
        var sanitized = newState
        sanitized.width = DeviceEmulationState.clampDimension(sanitized.width)
        sanitized.height = DeviceEmulationState.clampDimension(sanitized.height)
        state = sanitized
        syncControlsFromState()
        applyTheme()
        if notify {
            onEmulationStateChanged?(state)
        }
    }

    /// Updates the displayed zoom percentage when `state.zoom == .fitToWindow`.
    public func updateDisplayedEffectiveScale(_ scale: CGFloat) {
        displayedEffectiveScale = scale
        if state.zoom == .fitToWindow {
            updateDropdownTitle(zoomButton, text: state.zoom.toolbarTitle(effectiveScale: scale))
        }
    }

    /// Selects a device preset and notifies listeners.
    public func selectPreset(_ preset: DeviceEmulationPreset) {
        state.isEnabled = true
        state.applyPreset(preset)
        syncControlsFromState()
        applyTheme()
        onEmulationStateChanged?(state)
    }

    /// Parses and clamps user-entered width & height strings (`240...3840`), then notifies listeners.
    public func commitDimensions(widthText: String, heightText: String) {
        let parsedWidth = parseDimension(widthText) ?? state.width
        let parsedHeight = parseDimension(heightText) ?? state.height
        let clampedWidth = DeviceEmulationState.clampDimension(parsedWidth)
        let clampedHeight = DeviceEmulationState.clampDimension(parsedHeight)

        let changed = (clampedWidth != state.width || clampedHeight != state.height)
        state.setCustomDimensions(width: clampedWidth, height: clampedHeight)
        syncControlsFromState()
        applyTheme()
        if changed {
            onEmulationStateChanged?(state)
        }
    }

    /// Selects a zoom option and notifies listeners.
    public func selectZoom(_ zoom: DeviceZoomOption) {
        state.zoom = zoom
        if zoom != .fitToWindow {
            displayedEffectiveScale = zoom.fixedScale
        }
        syncControlsFromState()
        onEmulationStateChanged?(state)
    }

    /// Selects a network throttling preset and notifies listeners.
    public func selectNetworkThrottling(_ preset: NetworkThrottlingPreset) {
        state.networkThrottling = preset
        syncControlsFromState()
        onEmulationStateChanged?(state)
    }

    /// Swaps portrait/landscape dimensions and notifies listeners.
    public func toggleOrientation() {
        state.toggleOrientation()
        syncControlsFromState()
        applyTheme()
        onEmulationStateChanged?(state)
    }

    /// Exits Device Emulation Mode, emitting a disabled state and `onCloseRequested`.
    public func closeDeviceMode() {
        state.isEnabled = false
        onEmulationStateChanged?(state)
        onCloseRequested?()
    }

    // MARK: Native NSMenu Builders (SettingsView.swift NSMenu.popUp Convention)

    public func buildPresetMenu() -> NSMenu {
        let (menu, _) = makePresetMenuAndTargets()
        return menu
    }

    public func buildZoomMenu() -> NSMenu {
        let (menu, _) = makeZoomMenuAndTargets()
        return menu
    }

    public func buildNetworkThrottlingMenu() -> NSMenu {
        let (menu, _) = makeNetworkMenuAndTargets()
        return menu
    }

    private func makePresetMenuAndTargets() -> (NSMenu, [DeviceToolbarMenuTarget]) {
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.minimumWidth = 210
        var targets: [DeviceToolbarMenuTarget] = []

        func appendPresetItem(_ preset: DeviceEmulationPreset) {
            let target = DeviceToolbarMenuTarget { [weak self] in
                self?.selectPreset(preset)
            }
            targets.append(target)
            let title = preset.isResponsive
                ? preset.name
                : "\(preset.name) (\(preset.width) × \(preset.height))"
            let item = NSMenuItem(
                title: title,
                action: #selector(DeviceToolbarMenuTarget.invoke(_:)),
                keyEquivalent: ""
            )
            item.target = target
            item.representedObject = target
            item.state = (state.preset.id == preset.id) ? .on : .off
            item.isEnabled = true
            menu.addItem(item)
        }

        appendPresetItem(.responsive)
        menu.addItem(.separator())
        for preset in DeviceEmulationPreset.hardwarePresets {
            appendPresetItem(preset)
        }
        return (menu, targets)
    }

    private func makeZoomMenuAndTargets() -> (NSMenu, [DeviceToolbarMenuTarget]) {
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.minimumWidth = 140
        var targets: [DeviceToolbarMenuTarget] = []

        for option in DeviceZoomOption.allCases {
            let target = DeviceToolbarMenuTarget { [weak self] in
                self?.selectZoom(option)
            }
            targets.append(target)
            let item = NSMenuItem(
                title: option.displayTitle,
                action: #selector(DeviceToolbarMenuTarget.invoke(_:)),
                keyEquivalent: ""
            )
            item.target = target
            item.representedObject = target
            item.state = (state.zoom == option) ? .on : .off
            item.isEnabled = true
            menu.addItem(item)
        }
        return (menu, targets)
    }

    private func makeNetworkMenuAndTargets() -> (NSMenu, [DeviceToolbarMenuTarget]) {
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.minimumWidth = 160
        var targets: [DeviceToolbarMenuTarget] = []

        for preset in NetworkThrottlingPreset.allCases {
            let target = DeviceToolbarMenuTarget { [weak self] in
                self?.selectNetworkThrottling(preset)
            }
            targets.append(target)
            let item = NSMenuItem(
                title: preset.displayTitle,
                action: #selector(DeviceToolbarMenuTarget.invoke(_:)),
                keyEquivalent: ""
            )
            item.target = target
            item.representedObject = target
            item.state = (state.networkThrottling == preset) ? .on : .off
            item.isEnabled = true
            menu.addItem(item)
        }
        return (menu, targets)
    }

    private func popUpMenu(_ menu: NSMenu, retaining targets: [DeviceToolbarMenuTarget], below anchor: NSView) {
        let origin = NSPoint(x: 0, y: anchor.isFlipped ? anchor.bounds.height + 4 : -4)
        menu.popUp(positioning: nil, at: origin, in: anchor)
        _ = targets.count
    }

    // MARK: UI Sync Helpers

    private func syncControlsFromState() {
        updateDropdownTitle(presetButton, text: state.preset.name)
        widthField.stringValue = "\(state.width)"
        heightField.stringValue = "\(state.height)"
        updateDropdownTitle(zoomButton, text: state.zoom.toolbarTitle(effectiveScale: displayedEffectiveScale))
        updateDropdownTitle(networkButton, text: state.networkThrottling.displayTitle)
    }

    private func updateDropdownTitle(_ button: DeviceToolbarDropdownButton, text: String) {
        button.setLabelText(text)
    }

    private func parseDimension(_ rawText: String) -> Int? {
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let value = Int(trimmed) else { return nil }
        return value
    }

    // MARK: NSTextFieldDelegate

    public func controlTextDidEndEditing(_ obj: Notification) {
        commitDimensions(widthText: widthField.stringValue, heightText: heightField.stringValue)
    }

    public func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if commandSelector == #selector(NSResponder.insertNewline(_:)) {
            commitDimensions(widthText: widthField.stringValue, heightText: heightField.stringValue)
            window?.makeFirstResponder(nil)
            return true
        }
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            syncControlsFromState()
            window?.makeFirstResponder(nil)
            return true
        }
        return false
    }

    // MARK: Button Actions

    @objc private func handlePresetButtonClicked() {
        let (menu, targets) = makePresetMenuAndTargets()
        popUpMenu(menu, retaining: targets, below: presetButton)
    }

    @objc private func handleZoomButtonClicked() {
        let (menu, targets) = makeZoomMenuAndTargets()
        popUpMenu(menu, retaining: targets, below: zoomButton)
    }

    @objc private func handleNetworkButtonClicked() {
        let (menu, targets) = makeNetworkMenuAndTargets()
        popUpMenu(menu, retaining: targets, below: networkButton)
    }

    @objc private func handleRotateClicked() {
        toggleOrientation()
    }

    @objc private func handleCloseClicked() {
        closeDeviceMode()
    }
}
