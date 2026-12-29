import AppKit
import SwiftUI

// ============================================================================
// Project Prism for macOS — Native AppKit IME-Safe Text Field for Popovers
// ============================================================================
// Pure native AppKit `NSTextField` wrapped for SwiftUI `NSPopover` / `NSHostingController`.
//
// Why this exists instead of SwiftUI `TextField` inside `NSPopover`:
// 1. macOS Traditional Chinese Bopomofo (注音), Cangjie, Pinyin, and Japanese IMEs
//    rely on AppKit's Field Editor (`NSTextView` / `NSTextInputContext`) running inside
//    an active key window.
// 2. SwiftUI `TextField` re-writes `stringValue` during view updates while `hasMarkedText()`
//    is true, immediately breaking Bopomofo composition, and fires `.onSubmit` on the
//    Return key used to confirm IME candidates.
// 3. Inside an `NSPopover` over a Live CEF `RenderWidgetHostViewCocoa`, the popover window
//    must explicitly become key (`needsPanelToBecomeKey = true`, `window.makeKey()`) and
//    activate its `NSTextInputContext` after CEF releases focus.

public extension Notification.Name {
    /// Posted right before a popover containing native text input is presented.
    /// Browser window controllers should release Live CEF focus (`prism_cef_host_set_focus(handle, false)`
    /// and detach first responder from CEF) so macOS Text Services Manager attaches to the popover.
    static let prismPopoverWillPresentTextInput = Notification.Name(
        "com.projectprism.browser.popoverWillPresentTextInput"
    )

    /// Posted right after a popover containing native text input closes.
    static let prismPopoverDidCloseTextInput = Notification.Name(
        "com.projectprism.browser.popoverDidCloseTextInput"
    )
}

/// Pure native AppKit single-line text field with full macOS CJK IME (Bopomofo / Cangjie /
/// Pinyin / Japanese) composition support, `hasMarkedText()` protection, key-window activation,
/// and optional auto-focus for `NSPopover` forms.
@MainActor
public struct NativeIMETextField: NSViewRepresentable {
    public let placeholder: String
    @Binding public var text: String
    public var fontSize: CGFloat
    public var autoFocus: Bool
    public var onSubmit: (@MainActor () -> Void)?
    public var onCancel: (@MainActor () -> Void)?
    public var onFocusChanged: (@MainActor (Bool) -> Void)?

    @Environment(\.colorScheme) private var colorScheme

    public init(
        _ placeholder: String,
        text: Binding<String>,
        fontSize: CGFloat = 13,
        autoFocus: Bool = false,
        onSubmit: (@MainActor () -> Void)? = nil,
        onCancel: (@MainActor () -> Void)? = nil,
        onFocusChanged: (@MainActor (Bool) -> Void)? = nil
    ) {
        self.placeholder = placeholder
        self._text = text
        self.fontSize = fontSize
        self.autoFocus = autoFocus
        self.onSubmit = onSubmit
        self.onCancel = onCancel
        self.onFocusChanged = onFocusChanged
    }

    public func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    public func makeNSView(context: Context) -> PrismNativeIMETextFieldView {
        let field = PrismNativeIMETextFieldView(frame: .zero)
        field.delegate = context.coordinator
        field.autoFocusOnWindowAttach = autoFocus
        field.font = NSFont.systemFont(ofSize: fontSize)
        field.stringValue = text

        let coordinator = context.coordinator
        field.onFocusStateChanged = { [weak coordinator] focused in
            coordinator?.handleFocusChanged(focused)
        }
        field.onForceSyncText = { [weak coordinator] committedText in
            coordinator?.forceSyncCommittedText(committedText)
        }

        applyAppearance(to: field, isDark: colorScheme == .dark)
        return field
    }

    public func updateNSView(_ nsView: PrismNativeIMETextFieldView, context: Context) {
        context.coordinator.parent = self
        nsView.autoFocusOnWindowAttach = autoFocus
        nsView.font = NSFont.systemFont(ofSize: fontSize)
        applyAppearance(to: nsView, isDark: colorScheme == .dark)

        let coordinator = context.coordinator
        nsView.onFocusStateChanged = { [weak coordinator] focused in
            coordinator?.handleFocusChanged(focused)
        }
        nsView.onForceSyncText = { [weak coordinator] committedText in
            coordinator?.forceSyncCommittedText(committedText)
        }

        // CRITICAL IME INVARIANT:
        // Never overwrite `nsView.stringValue` while Bopomofo/CJK marked-text composition is active;
        // doing so discards the active input session and breaks candidate selection.
        let isComposingMarkedText = (nsView.currentEditor() as? NSTextView)?.hasMarkedText() == true
        if !isComposingMarkedText && nsView.stringValue != text {
            nsView.stringValue = text
        }
    }

    /// Commits any in-progress IME marked text in `window` and flushes it into the bound SwiftUI state.
    /// Call this at the top of Save/Submit button actions in case the user clicked a button mid-composition.
    @MainActor
    public static func commitActiveIMEComposition(in window: NSWindow? = nil) {
        let targetWindow = window
            ?? NSApp.keyWindow
            ?? NSApp.windows.first(where: { $0.firstResponder is NSTextView })
        guard let targetWindow,
              let editor = targetWindow.firstResponder as? NSTextView
        else {
            return
        }
        if editor.hasMarkedText() {
            editor.unmarkText()
        }
        if let field = (editor.delegate as AnyObject?) as? PrismNativeIMETextFieldView {
            let committed = editor.string
            field.stringValue = committed
            field.onForceSyncText?(committed)
        }
    }

    /// Ensures the popover window hosting `view` becomes key and activates macOS TSM input context.
    @MainActor
    public static func promotePopoverWindowToKey(
        popover: NSPopover,
        anchorWindow: NSWindow?
    ) {
        if let anchorWindow {
            // Detach AppKit first responder from main window (including Live CEF RenderWidgetHostViewCocoa)
            // so macOS Text Services Manager hands keyboard & IME ownership cleanly to the popover.
            anchorWindow.makeFirstResponder(nil)
        }
        NSApp.activate(ignoringOtherApps: true)
        if let popoverWindow = popover.contentViewController?.view.window {
            popoverWindow.makeKey()
        }
        Task { @MainActor [weak popover] in
            guard let popover, popover.isShown else { return }
            NSApp.activate(ignoringOtherApps: true)
            popover.contentViewController?.view.window?.makeKey()
        }
    }

    private func applyAppearance(to field: PrismNativeIMETextFieldView, isDark: Bool) {
        let primaryColor = isDark
            ? NSColor(white: 0.94, alpha: 1.0)
            : NSColor(red: 0x1B / 255.0, green: 0x1D / 255.0, blue: 0x24 / 255.0, alpha: 1.0)
        let placeholderColor = isDark
            ? NSColor(white: 0.62, alpha: 0.85)
            : NSColor(red: 0x67 / 255.0, green: 0x6D / 255.0, blue: 0x7C / 255.0, alpha: 0.85)

        field.textColor = primaryColor
        field.placeholderAttributedString = NSAttributedString(
            string: placeholder,
            attributes: [
                .font: NSFont.systemFont(ofSize: fontSize),
                .foregroundColor: placeholderColor,
            ]
        )
        if let editor = field.currentEditor() as? NSTextView {
            editor.insertionPointColor = primaryColor
            editor.textColor = primaryColor
        }
    }

    // MARK: - NSTextFieldDelegate Coordinator

    @MainActor
    public final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: NativeIMETextField

        init(parent: NativeIMETextField) {
            self.parent = parent
        }

        public func controlTextDidBeginEditing(_ obj: Notification) {
            guard let field = obj.object as? NSTextField else { return }
            if let editor = field.currentEditor() as? NSTextView {
                editor.insertionPointColor = field.textColor ?? .labelColor
                editor.inputContext?.activate()
            }
            parent.onFocusChanged?(true)
        }

        public func controlTextDidChange(_ obj: Notification) {
            guard let field = obj.object as? NSTextField else { return }
            // CRITICAL: Skip pushing intermediate Bopomofo/CJK marked-text keystrokes back into
            // SwiftUI state while IME composition is active so SwiftUI re-renders cannot interrupt IME.
            if let editor = field.currentEditor() as? NSTextView, editor.hasMarkedText() {
                return
            }
            let updated = field.stringValue
            if parent.text != updated {
                parent.text = updated
            }
        }

        public func controlTextDidEndEditing(_ obj: Notification) {
            guard let field = obj.object as? NSTextField else { return }
            let finalValue = field.stringValue
            if parent.text != finalValue {
                parent.text = finalValue
            }
            parent.onFocusChanged?(false)
        }

        public func control(
            _ control: NSControl,
            textView: NSTextView,
            doCommandBy commandSelector: Selector
        ) -> Bool {
            if commandSelector == #selector(NSResponder.insertNewline(_:))
                || commandSelector == #selector(NSResponder.insertNewlineIgnoringFieldEditor(_:))
            {
                // Never intercept Return while Bopomofo / Cangjie / Pinyin / Japanese IME is composing.
                if textView.hasMarkedText() {
                    return false
                }
                let committed = textView.string
                if parent.text != committed {
                    parent.text = committed
                }
                if let onSubmit = parent.onSubmit {
                    onSubmit()
                    return true
                }
                return false
            }

            if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
                // Let Esc cancel active IME composition first rather than closing the form/popover.
                if textView.hasMarkedText() {
                    return false
                }
                if let onCancel = parent.onCancel {
                    onCancel()
                    return true
                }
                return false
            }

            return false
        }

        func handleFocusChanged(_ focused: Bool) {
            parent.onFocusChanged?(focused)
        }

        func forceSyncCommittedText(_ committedText: String) {
            if parent.text != committedText {
                parent.text = committedText
            }
        }
    }
}

// MARK: - Vertically-Centered Single-Line AppKit NSTextField & Cell

/// Custom `NSTextField` ensuring reliable key-window activation, CJK IME `NSTextInputContext`
/// handoff inside `NSPopover`, and clean single-line horizontal scrolling.
@MainActor
public final class PrismNativeIMETextFieldView: NSTextField {
    var autoFocusOnWindowAttach: Bool = false
    var onFocusStateChanged: (@MainActor (Bool) -> Void)?
    var onForceSyncText: (@MainActor (String) -> Void)?

    private var hasPerformedAutoFocus: Bool = false

    public override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        cell = VerticallyCenteredIMETextFieldCell(textCell: "")
        isEditable = true
        isSelectable = true
        isBordered = false
        isBezeled = false
        drawsBackground = false
        focusRingType = .none
        usesSingleLineMode = true
        lineBreakMode = .byClipping
        cell?.isScrollable = true
        cell?.wraps = false
        allowsEditingTextAttributes = false
        translatesAutoresizingMaskIntoConstraints = false
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    public override var acceptsFirstResponder: Bool {
        true
    }

    /// Tells AppKit (`_NSPopoverWindow` / `NSPanel`) that clicking this text field MUST make
    /// the enclosing popover window the key window so macOS TSM / Bopomofo IME attaches properly.
    public override var needsPanelToBecomeKey: Bool {
        true
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard autoFocusOnWindowAttach, window != nil, !hasPerformedAutoFocus else { return }
        hasPerformedAutoFocus = true
        Task { @MainActor [weak self] in
            self?.focusForIMEInput()
        }
    }

    public override func mouseDown(with event: NSEvent) {
        prepareWindowForIMEInput()
        super.mouseDown(with: event)
        activateFieldEditorInputContext()
    }

    public override func becomeFirstResponder() -> Bool {
        prepareWindowForIMEInput()
        let accepted = super.becomeFirstResponder()
        if accepted {
            activateFieldEditorInputContext()
            onFocusStateChanged?(true)
        }
        return accepted
    }

    /// Explicitly makes the popover window key, assigns first responder, places caret at end,
    /// and activates the Field Editor's `NSTextInputContext`.
    public func focusForIMEInput() {
        guard let window else { return }
        prepareWindowForIMEInput()
        if window.firstResponder !== self && window.firstResponder !== currentEditor() {
            window.makeFirstResponder(self)
        }
        if let editor = currentEditor() as? NSTextView {
            let length = (editor.string as NSString).length
            editor.setSelectedRange(NSRange(location: length, length: 0))
            editor.insertionPointColor = textColor ?? .labelColor
            editor.inputContext?.activate()
        }
    }

    private func prepareWindowForIMEInput() {
        NSApp.activate(ignoringOtherApps: true)
        if let parentWindow = window?.parent {
            parentWindow.makeFirstResponder(nil)
            NotificationCenter.default.post(
                name: .prismPopoverWillPresentTextInput,
                object: parentWindow
            )
        }
        if let window, !window.isKeyWindow {
            window.makeKey()
        }
    }

    private func activateFieldEditorInputContext() {
        if let editor = currentEditor() as? NSTextView {
            editor.insertionPointColor = textColor ?? .labelColor
            editor.inputContext?.activate()
        }
    }
}

/// Vertically centers single-line text and IME marked-text underlines inside custom-height input boxes.
@MainActor
private final class VerticallyCenteredIMETextFieldCell: NSTextFieldCell {
    private func verticallyCenteredRect(for rect: NSRect) -> NSRect {
        guard rect.height > 0 && rect.width > 0 else { return rect }
        let contentHeight = cellSize(forBounds: rect).height
        let deltaY = max(0, floor((rect.height - contentHeight) / 2.0))
        return NSRect(
            x: rect.origin.x,
            y: rect.origin.y + deltaY,
            width: rect.width,
            height: min(rect.height, contentHeight + 2)
        )
    }

    override func drawingRect(forBounds rect: NSRect) -> NSRect {
        verticallyCenteredRect(for: super.drawingRect(forBounds: rect))
    }

    override func edit(
        withFrame rect: NSRect,
        in controlView: NSView,
        editor textObj: NSText,
        delegate: Any?,
        event: NSEvent?
    ) {
        super.edit(
            withFrame: verticallyCenteredRect(for: rect),
            in: controlView,
            editor: textObj,
            delegate: delegate,
            event: event
        )
    }

    override func select(
        withFrame rect: NSRect,
        in controlView: NSView,
        editor textObj: NSText,
        delegate: Any?,
        start selStart: Int,
        length selLength: Int
    ) {
        super.select(
            withFrame: verticallyCenteredRect(for: rect),
            in: controlView,
            editor: textObj,
            delegate: delegate,
            start: selStart,
            length: selLength
        )
    }
}
