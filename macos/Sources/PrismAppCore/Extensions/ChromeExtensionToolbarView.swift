import AppKit
import SwiftUI

// ============================================================================
// Project Prism for macOS — Brave-Style Extensions Floating Card & Controller
// ============================================================================
// Pure native borderless AppKit `NSPanel` anchored flush 6pt beneath the
// toolbar puzzle button and strictly clamped inside the browser window's
// horizontal bounds (12pt inset). Replaces arrowed `NSPopover`, removes the
// redundant `+` button, pink/red banner, and duplicate Web Store button.

// MARK: - Extension Toolbar Actions

/// Decoupled action callbacks exposed by `ChromeExtensionToolbarView` to browser window controllers.
public struct ChromeExtensionToolbarActions: Sendable {
    public var onOpenURL: @MainActor @Sendable (String) -> Void
    public var onOpenExtensionPopup: @MainActor @Sendable (ChromeExtensionRecord) -> Void
    public var onOpenExtensionOptions: @MainActor @Sendable (ChromeExtensionRecord) -> Void
    public var onOpenExtensionsSettings: @MainActor @Sendable () -> Void
    public var onExtensionActivated: @MainActor @Sendable (ChromeExtensionRecord) -> Void
    public var onRequestClose: @MainActor @Sendable () -> Void
    public var onRequestRelaunch: @MainActor @Sendable () -> Void

    public init(
        onOpenURL: @escaping @MainActor @Sendable (String) -> Void = { _ in },
        onOpenExtensionPopup: @escaping @MainActor @Sendable (ChromeExtensionRecord) -> Void = { _ in },
        onOpenExtensionOptions: @escaping @MainActor @Sendable (ChromeExtensionRecord) -> Void = { _ in },
        onOpenExtensionsSettings: @escaping @MainActor @Sendable () -> Void = {},
        onExtensionActivated: @escaping @MainActor @Sendable (ChromeExtensionRecord) -> Void = { _ in },
        onRequestClose: @escaping @MainActor @Sendable () -> Void = {},
        onRequestRelaunch: @escaping @MainActor @Sendable () -> Void = {
            NotificationCenter.default.post(name: .prismRequestAppRelaunch, object: nil)
        }
    ) {
        self.onOpenURL = onOpenURL
        self.onOpenExtensionPopup = onOpenExtensionPopup
        self.onOpenExtensionOptions = onOpenExtensionOptions
        self.onOpenExtensionsSettings = onOpenExtensionsSettings
        self.onExtensionActivated = onExtensionActivated
        self.onRequestClose = onRequestClose
        self.onRequestRelaunch = onRequestRelaunch
    }
}

// MARK: - Native Borderless Floating Panel

/// Pure native AppKit borderless floating panel for the toolbar Extensions menu.
@MainActor
public final class ChromeExtensionFloatingPanel: NSPanel {
    public init(contentRect: NSRect) {
        super.init(
            contentRect: contentRect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        isReleasedWhenClosed = false
        isFloatingPanel = true
        level = .floating
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        hidesOnDeactivate = false
        becomesKeyOnlyIfNeeded = false
        animationBehavior = .utilityWindow
        collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary, .transient]
    }

    public override var canBecomeKey: Bool { true }
    public override var canBecomeMain: Bool { false }
}

/// Non-isolated RAII monitor & notification owner ensuring clean teardown under Swift 6.
private final class ExtensionToolbarMonitorBox: @unchecked Sendable {
    private let lock = NSLock()
    private var eventMonitors: [Any] = []
    private var notificationTokens: [NSObjectProtocol] = []
    private let notificationCenter: NotificationCenter

    init(notificationCenter: NotificationCenter = .default) {
        self.notificationCenter = notificationCenter
    }

    func addEventMonitor(_ monitor: Any?) {
        guard let monitor else { return }
        lock.lock()
        eventMonitors.append(monitor)
        lock.unlock()
    }

    func addNotificationToken(_ token: NSObjectProtocol) {
        lock.lock()
        notificationTokens.append(token)
        lock.unlock()
    }

    func removeAll() {
        lock.lock()
        let monitors = eventMonitors
        let tokens = notificationTokens
        eventMonitors.removeAll()
        notificationTokens.removeAll()
        lock.unlock()

        for monitor in monitors {
            NSEvent.removeMonitor(monitor)
        }
        for token in tokens {
            notificationCenter.removeObserver(token)
        }
    }

    deinit {
        removeAll()
    }
}

// MARK: - Native AppKit `NSMenu.popUp` Ellipsis Button (Zero SwiftUI Menu Arrow)

@MainActor
private struct NativeExtensionOverflowMenuButton: NSViewRepresentable {
    let record: ChromeExtensionRecord
    let manager: ChromeExtensionManager
    let actions: ChromeExtensionToolbarActions
    let isDark: Bool
    let onMenuPresentationChanged: (Bool) -> Void

    func makeNSView(context: Context) -> OverflowMenuHostButton {
        let button = OverflowMenuHostButton()
        button.configure(
            record: record,
            manager: manager,
            actions: actions,
            isDark: isDark,
            onMenuPresentationChanged: onMenuPresentationChanged
        )
        return button
    }

    func updateNSView(_ nsView: OverflowMenuHostButton, context: Context) {
        nsView.configure(
            record: record,
            manager: manager,
            actions: actions,
            isDark: isDark,
            onMenuPresentationChanged: onMenuPresentationChanged
        )
    }
}

@MainActor
private final class OverflowMenuHostButton: NSButton {
    private var record: ChromeExtensionRecord?
    private weak var manager: ChromeExtensionManager?
    private var actions: ChromeExtensionToolbarActions = ChromeExtensionToolbarActions()
    private var onMenuPresentationChanged: ((Bool) -> Void)?
    private var isHovered = false
    private var trackingArea: NSTrackingArea?
    private var isDarkMode = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        isBordered = false
        wantsLayer = true
        layer?.cornerRadius = 5
        image = NSImage(systemSymbolName: "ellipsis", accessibilityDescription: "更多動作")?
            .withSymbolConfiguration(.init(pointSize: 12, weight: .medium))
        toolTip = "更多動作"
        target = self
        action = #selector(handleClicked)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    func configure(
        record: ChromeExtensionRecord,
        manager: ChromeExtensionManager,
        actions: ChromeExtensionToolbarActions,
        isDark: Bool,
        onMenuPresentationChanged: @escaping (Bool) -> Void
    ) {
        self.record = record
        self.manager = manager
        self.actions = actions
        self.isDarkMode = isDark
        self.onMenuPresentationChanged = onMenuPresentationChanged
        refreshVisuals()
    }

    private func refreshVisuals() {
        contentTintColor = isDarkMode
            ? NSColor(srgbRed: 0xA6 / 255.0, green: 0xAA / 255.0, blue: 0xB8 / 255.0, alpha: 1.0)
            : NSColor(srgbRed: 0x56 / 255.0, green: 0x5B / 255.0, blue: 0x66 / 255.0, alpha: 1.0)
        layer?.backgroundColor = isHovered
            ? (isDarkMode
                ? NSColor.white.withAlphaComponent(0.10).cgColor
                : NSColor.black.withAlphaComponent(0.06).cgColor)
            : NSColor.clear.cgColor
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
        refreshVisuals()
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        refreshVisuals()
    }

    @objc private func handleClicked() {
        guard let record else { return }
        let menu = NSMenu(title: record.name)
        menu.autoenablesItems = false

        if record.effectivePopupPath != nil {
            let popupItem = NSMenuItem(
                title: record.popupPath != nil ? "開啟擴充功能視窗" : "開啟擴充功能面板",
                action: #selector(handleOpenPopup),
                keyEquivalent: ""
            )
            popupItem.target = self
            menu.addItem(popupItem)
        }
        if record.optionsPage != nil {
            let optItem = NSMenuItem(title: "選項", action: #selector(handleOpenOptions), keyEquivalent: "")
            optItem.target = self
            menu.addItem(optItem)
        }

        let toggleItem = NSMenuItem(
            title: record.isEnabled ? "停用" : "啟用",
            action: #selector(handleToggleEnabled),
            keyEquivalent: ""
        )
        toggleItem.target = self
        menu.addItem(toggleItem)

        let reloadItem = NSMenuItem(title: "重新載入", action: #selector(handleReload), keyEquivalent: "")
        reloadItem.target = self
        menu.addItem(reloadItem)

        if let storeURL = record.sourceStoreURL, !storeURL.isEmpty {
            let storeItem = NSMenuItem(title: "在商店中檢視", action: #selector(handleViewInStore), keyEquivalent: "")
            storeItem.target = self
            menu.addItem(storeItem)
        }

        let finderItem = NSMenuItem(title: "在 Finder 中顯示", action: #selector(handleRevealInFinder), keyEquivalent: "")
        finderItem.target = self
        menu.addItem(finderItem)

        menu.addItem(.separator())

        let removeItem = NSMenuItem(title: "移除擴充功能", action: #selector(handleRemove), keyEquivalent: "")
        removeItem.target = self
        menu.addItem(removeItem)

        onMenuPresentationChanged?(true)
        defer { onMenuPresentationChanged?(false) }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: bounds.height + 4), in: self)
    }

    @objc private func handleOpenPopup() {
        guard let record else { return }
        actions.onRequestClose()
        actions.onOpenExtensionPopup(record)
    }

    @objc private func handleOpenOptions() {
        guard let record else { return }
        actions.onOpenExtensionOptions(record)
        actions.onRequestClose()
    }

    @objc private func handleToggleEnabled() {
        guard let record, let manager else { return }
        let next = !record.isEnabled
        manager.setEnabled(next, forID: record.id)
        if next, let updated = manager.extensionRecord(forID: record.id) {
            actions.onExtensionActivated(updated)
        }
    }

    @objc private func handleReload() {
        guard let record, let manager else { return }
        _ = try? manager.reloadExtension(id: record.id)
    }

    @objc private func handleViewInStore() {
        guard let storeURL = record?.sourceStoreURL, !storeURL.isEmpty else { return }
        actions.onOpenURL(storeURL)
        actions.onRequestClose()
    }

    @objc private func handleRevealInFinder() {
        guard let path = record?.installPath else { return }
        NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: path)
    }

    @objc private func handleRemove() {
        guard let record, let manager else { return }
        manager.removeExtension(id: record.id)
    }
}

// MARK: - Brave 1:1 SwiftUI Extension Toolbar View

/// Clean, compact Brave-style Extensions floating card (`320pt` wide) with pin toggles,
/// live MB download progress, native `NSMenu.popUp` overflow actions, and zero duplicate CTAs.
@MainActor
public struct ChromeExtensionToolbarView: View {
    public static let preferredWidth: CGFloat = 320
    public static let maxPanelHeight: CGFloat = 440

    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject private var manager: ChromeExtensionManager
    private let currentPageURL: String?
    private let currentPageTitle: String?
    private let actions: ChromeExtensionToolbarActions
    private let onMenuPresentationChanged: (Bool) -> Void

    @State private var hoveredExtensionID: String?
    @State private var hoveredFooterID: String?

    public init(
        manager: ChromeExtensionManager = .shared,
        currentPageURL: String? = nil,
        currentPageTitle: String? = nil,
        actions: ChromeExtensionToolbarActions = ChromeExtensionToolbarActions(),
        onMenuPresentationChanged: @escaping (Bool) -> Void = { _ in }
    ) {
        self.manager = manager
        self.currentPageURL = currentPageURL
        self.currentPageTitle = currentPageTitle
        self.actions = actions
        self.onMenuPresentationChanged = onMenuPresentationChanged
    }

    /// Formats byte progress for display (e.g. `"18.4 / 33.3 MB (55%)"` or `"4.2 MB"`).
    public static func formatDownloadProgressText(receivedBytes: Int64, expectedBytes: Int64) -> String {
        let receivedMB = Double(max(0, receivedBytes)) / (1024.0 * 1024.0)
        if expectedBytes > 0 {
            let expectedMB = Double(expectedBytes) / (1024.0 * 1024.0)
            let pct = Int((min(max(Double(receivedBytes) / Double(expectedBytes), 0.0), 1.0) * 100.0).rounded())
            return String(format: "%.1f / %.1f MB (%d%%)", receivedMB, expectedMB, pct)
        }
        return String(format: "%.1f MB", receivedMB)
    }

    private var isDark: Bool { colorScheme == .dark }

    private var cardBackground: Color {
        isDark
            ? Color(red: 0x1E / 255.0, green: 0x1F / 255.0, blue: 0x26 / 255.0)
            : Color.white
    }

    private var cardBorder: Color {
        isDark ? Color.white.opacity(0.12) : Color.black.opacity(0.10)
    }

    private var separatorColor: Color {
        isDark ? Color.white.opacity(0.08) : Color.black.opacity(0.08)
    }

    private var primaryText: Color {
        isDark ? Color(red: 0.93, green: 0.94, blue: 0.96) : Color(red: 0.11, green: 0.12, blue: 0.15)
    }

    private var secondaryText: Color {
        isDark ? Color(red: 0.64, green: 0.66, blue: 0.72) : Color(red: 0.40, green: 0.43, blue: 0.49)
    }

    private var rowHoverFill: Color {
        isDark ? Color.white.opacity(0.07) : Color.black.opacity(0.05)
    }

    private var subtleBannerFill: Color {
        isDark ? Color.white.opacity(0.045) : Color(red: 0.96, green: 0.965, blue: 0.985)
    }

    private var brandIndigo: Color {
        isDark ? Color(red: 0.49, green: 0.52, blue: 0.98) : Color(red: 0.37, green: 0.39, blue: 0.90)
    }

    private var activeStorePage: ChromeWebStorePageInfo? {
        if let currentPageURL, !currentPageURL.isEmpty {
            return ChromeExtensionManager.detectChromeWebStorePage(
                url: currentPageURL,
                title: currentPageTitle
            )
        }
        return manager.detectedStorePage
    }

    private var uninstalledActiveStorePage: ChromeWebStorePageInfo? {
        guard let page = activeStorePage,
              manager.extensionRecord(forID: page.extensionID) == nil,
              !manager.installState.isBusy
        else {
            return nil
        }
        return page
    }

    private var hasPendingRestartExtensions: Bool {
        manager.extensions.contains { manager.requiresRestartToActivate($0) }
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            headerSection
            thinDivider

            if manager.installState.isBusy {
                installProgressRow
                thinDivider
            } else if case .failed(_, let message) = manager.installState {
                errorRow(message: message)
                thinDivider
            }

            if let storePage = uninstalledActiveStorePage {
                storeInstallRow(for: storePage)
                thinDivider
            }

            if hasPendingRestartExtensions {
                restartPromptRow
                thinDivider
            }

            extensionsListSection

            thinDivider
            footerActionsSection
        }
        .frame(width: Self.preferredWidth)
        .background(cardBackground)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(cardBorder, lineWidth: 1)
        )
    }

    private var thinDivider: some View {
        Rectangle()
            .fill(separatorColor)
            .frame(height: 1)
    }

    // MARK: - Header (Brave 1:1: Title + Close `×`, No `+` Button)

    private var headerSection: some View {
        HStack(spacing: 8) {
            Text("擴充功能")
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundStyle(primaryText)

            Spacer()

            Button {
                actions.onRequestClose()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(secondaryText)
                    .frame(width: 22, height: 22)
                    .background(
                        Circle()
                            .fill(isDark ? Color.white.opacity(0.06) : Color.black.opacity(0.05))
                    )
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .help("關閉")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    // MARK: - Neutral / Indigo Streaming Download Progress Row

    @ViewBuilder
    private var installProgressRow: some View {
        VStack(alignment: .leading, spacing: 6) {
            switch manager.installState {
            case .downloading(_, let receivedBytes, let expectedBytes):
                HStack(spacing: 6) {
                    Text("正在下載擴充功能")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(primaryText)
                    Spacer()
                    Text(Self.formatDownloadProgressText(receivedBytes: receivedBytes, expectedBytes: expectedBytes))
                        .font(.system(size: 11, weight: .medium).monospacedDigit())
                        .foregroundStyle(secondaryText)
                }

                if let fraction = manager.installState.progressFraction {
                    GeometryReader { proxy in
                        ZStack(alignment: .leading) {
                            Capsule()
                                .fill(isDark ? Color.white.opacity(0.10) : Color.black.opacity(0.08))
                            Capsule()
                                .fill(brandIndigo)
                                .frame(width: max(6, proxy.size.width * CGFloat(fraction)))
                        }
                    }
                    .frame(height: 4)
                } else {
                    ProgressView()
                        .progressViewStyle(.linear)
                        .tint(brandIndigo)
                        .controlSize(.mini)
                }

            case .extracting:
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.mini)
                    Text("正在驗證與解壓縮套件…")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(primaryText)
                    Spacer()
                }

            case .idle, .failed:
                EmptyView()
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .background(subtleBannerFill)
    }

    // MARK: - Dismissible Error Row

    private func errorRow(message: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(Color.orange)
                .padding(.top, 1)

            Text(message)
                .font(.system(size: 11.5))
                .foregroundStyle(primaryText)
                .fixedSize(horizontal: false, vertical: true)

            Spacer(minLength: 4)

            Button {
                manager.clearInstallError()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(secondaryText)
                    .frame(width: 18, height: 18)
            }
            .buttonStyle(.plain)
            .help("關閉錯誤訊息")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(Color.orange.opacity(isDark ? 0.12 : 0.08))
    }

    // MARK: - Soft Single-Line Active CWS Install Row (Never Pink/Red)

    private func storeInstallRow(for storePage: ChromeWebStorePageInfo) -> some View {
        Button {
            Task {
                if let record = try? await manager.installFromWebStore(
                    input: storePage.extensionID,
                    sourceURL: storePage.pageURL
                ) {
                    actions.onExtensionActivated(record)
                }
            }
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "arrow.down.circle")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(brandIndigo)

                Text("安裝「\(storePage.displayName)」")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(primaryText)
                    .lineLimit(1)
                    .truncationMode(.tail)

                Spacer()
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
            .background(subtleBannerFill)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    // MARK: - Soft Single-Line Restart Row

    private var restartPromptRow: some View {
        HStack(spacing: 8) {
            Text("重新啟動 Prism 以啟用完整背景服務")
                .font(.system(size: 11.5))
                .foregroundStyle(secondaryText)
                .lineLimit(1)
                .truncationMode(.tail)

            Spacer(minLength: 6)

            Button {
                actions.onRequestClose()
                actions.onRequestRelaunch()
            } label: {
                Text("立即重新啟動")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(brandIndigo)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3.5)
                    .background(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(brandIndigo.opacity(isDark ? 0.18 : 0.11))
                    )
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(subtleBannerFill)
    }

    // MARK: - Installed Extensions List (Zero Duplicate Web Store Button)

    private var extensionsListSection: some View {
        Group {
            if manager.extensions.isEmpty {
                Text("尚未安裝擴充功能")
                    .font(.system(size: 12))
                    .foregroundStyle(secondaryText)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.vertical, 22)
                    .padding(.horizontal, 14)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(manager.extensions) { ext in
                            extensionRow(ext)
                        }
                    }
                    .padding(.vertical, 6)
                    .padding(.horizontal, 6)
                }
                .frame(maxHeight: 248)
            }
        }
    }

    private func extensionRow(_ ext: ChromeExtensionRecord) -> some View {
        let isHovered = hoveredExtensionID == ext.id

        return HStack(spacing: 8) {
            Button {
                openPrimarySurface(for: ext)
            } label: {
                HStack(spacing: 9) {
                    extensionIcon(for: ext)

                    Text(ext.name)
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(ext.isEnabled ? primaryText : secondaryText)
                        .lineLimit(1)
                        .truncationMode(.tail)

                    Spacer(minLength: 4)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(ext.effectivePopupPath != nil ? "開啟「\(ext.name)」" : ext.name)

            Button {
                manager.setPinnedToToolbar(!ext.isPinnedToToolbar, forID: ext.id)
            } label: {
                Image(systemName: ext.isPinnedToToolbar ? "pin.fill" : "pin")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(ext.isPinnedToToolbar ? brandIndigo : secondaryText)
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(ext.isPinnedToToolbar ? "從工具列取消釘選" : "釘選至工具列")

            NativeExtensionOverflowMenuButton(
                record: ext,
                manager: manager,
                actions: actions,
                isDark: isDark,
                onMenuPresentationChanged: onMenuPresentationChanged
            )
            .frame(width: 24, height: 24)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(isHovered ? rowHoverFill : Color.clear)
        )
        .onHover { hovering in
            hoveredExtensionID = hovering ? ext.id : (hoveredExtensionID == ext.id ? nil : hoveredExtensionID)
        }
    }

    @ViewBuilder
    private func extensionIcon(for ext: ChromeExtensionRecord) -> some View {
        if let iconPath = ext.iconPath, let nsImage = NSImage(contentsOfFile: iconPath) {
            Image(nsImage: nsImage)
                .resizable()
                .interpolation(.high)
                .aspectRatio(contentMode: .fit)
                .frame(width: 20, height: 20)
                .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                .opacity(ext.isEnabled ? 1.0 : 0.45)
        } else {
            ZStack {
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .fill(isDark ? Color.white.opacity(0.08) : Color.black.opacity(0.06))
                    .frame(width: 20, height: 20)
                Image(systemName: "puzzlepiece.extension")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(ext.isEnabled ? secondaryText : secondaryText.opacity(0.5))
            }
        }
    }

    private func openPrimarySurface(for ext: ChromeExtensionRecord) {
        if ext.effectivePopupPath != nil {
            actions.onRequestClose()
            actions.onOpenExtensionPopup(ext)
        } else if ext.optionsPage != nil {
            actions.onOpenExtensionOptions(ext)
            actions.onRequestClose()
        } else if let storeURL = ext.sourceStoreURL, !storeURL.isEmpty {
            actions.onOpenURL(storeURL)
            actions.onRequestClose()
        } else {
            actions.onOpenExtensionsSettings()
            actions.onRequestClose()
        }
    }

    // MARK: - Footer Actions (Single Web Store Entry + Manage Extensions)

    private var footerActionsSection: some View {
        VStack(alignment: .leading, spacing: 2) {
            footerRowButton(
                id: "store",
                title: "前往 Chrome 線上應用程式商店",
                systemImage: "bag"
            ) {
                actions.onOpenURL(ChromeExtensionManager.chromeWebStoreURLString)
                actions.onRequestClose()
            }

            footerRowButton(
                id: "manage",
                title: "管理擴充功能",
                systemImage: "slider.horizontal.3"
            ) {
                actions.onOpenExtensionsSettings()
                actions.onRequestClose()
            }
        }
        .padding(.vertical, 6)
        .padding(.horizontal, 6)
    }

    private func footerRowButton(
        id: String,
        title: String,
        systemImage: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: systemImage)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(secondaryText)
                    .frame(width: 18)
                Text(title)
                    .font(.system(size: 12))
                    .foregroundStyle(primaryText)
                Spacer()
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(hoveredFooterID == id ? rowHoverFill : Color.clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            hoveredFooterID = hovering ? id : (hoveredFooterID == id ? nil : hoveredFooterID)
        }
    }
}

// MARK: - AppKit Floating Card Controller (Replaces Arrowed NSPopover)

/// Pure native borderless child `NSPanel` controller presenting `ChromeExtensionToolbarView`
/// flush `6pt` below the toolbar puzzle button and strictly clamped inside the browser window.
@MainActor
public final class ChromeExtensionToolbarPopoverController: NSObject, ObservableObject {
    public static let defaultPanelWidth: CGFloat = ChromeExtensionToolbarView.preferredWidth
    public static let verticalAnchorGap: CGFloat = 6
    public static let windowHorizontalInset: CGFloat = 12
    public static let screenBottomMargin: CGFloat = 10

    private let manager: ChromeExtensionManager
    private let notificationCenter: NotificationCenter
    private weak var anchorWindow: NSWindow?
    private weak var anchorView: NSView?
    private var currentPanelSize: NSSize = NSSize(width: ChromeExtensionToolbarView.preferredWidth, height: 220)
    private let monitorBox: ExtensionToolbarMonitorBox
    private var isPresentingContextMenu = false

    /// Invoked immediately before the panel opens so the host window can release Live CEF focus.
    public var onWillPresent: (() -> Void)?
    /// Invoked immediately after the panel closes.
    public var onDidClose: (() -> Void)?

    /// Inspectable live `NSPanel` while presented (for AppKit integration & tests).
    public private(set) var panel: ChromeExtensionFloatingPanel?
    /// Most recently computed and applied panel frame in screen coordinates.
    public private(set) var currentPanelFrame: NSRect?
    @Published public private(set) var isShown: Bool = false

    public init(
        manager: ChromeExtensionManager = .shared,
        notificationCenter: NotificationCenter = .default
    ) {
        self.manager = manager
        self.notificationCenter = notificationCenter
        self.monitorBox = ExtensionToolbarMonitorBox(notificationCenter: .default)
        super.init()
    }

    /// Computes a deterministic floating card frame in macOS screen coordinates:
    /// - Vertically: flush `6pt` below `anchorRectInScreen.minY` (never detached).
    /// - Horizontally: aligned near `anchorRectInScreen.maxX` and strictly clamped inside
    ///   `[windowFrameInScreen.minX + 12, windowFrameInScreen.maxX - 12]` and `visibleScreenFrame`.
    public static func computePanelFrame(
        anchorRectInScreen: NSRect,
        windowFrameInScreen: NSRect,
        visibleScreenFrame: NSRect,
        panelSize: NSSize
    ) -> NSRect {
        let inset = Self.windowHorizontalInset
        let topY = anchorRectInScreen.minY - Self.verticalAnchorGap
        var originY = topY - panelSize.height

        let minY = visibleScreenFrame.minY + Self.screenBottomMargin
        let maxOriginY = max(minY, visibleScreenFrame.maxY - panelSize.height - Self.screenBottomMargin)
        if originY < minY {
            originY = min(minY, maxOriginY)
        } else if originY > maxOriginY {
            originY = maxOriginY
        }

        let idealMaxX = anchorRectInScreen.maxX + 12
        let rightLimit = min(windowFrameInScreen.maxX - inset, visibleScreenFrame.maxX - inset)
        let clampedMaxX = min(idealMaxX, rightLimit)
        let leftLimit = max(windowFrameInScreen.minX + inset, visibleScreenFrame.minX + inset)
        let originX = max(leftLimit, clampedMaxX - panelSize.width)

        return NSRect(
            x: floor(originX),
            y: floor(originY),
            width: panelSize.width,
            height: panelSize.height
        )
    }

    public func toggle(
        relativeTo positioningView: NSView,
        currentPageURL: String?,
        currentPageTitle: String?,
        actions: ChromeExtensionToolbarActions
    ) {
        if isShown {
            close()
            return
        }
        present(
            relativeTo: positioningView,
            currentPageURL: currentPageURL,
            currentPageTitle: currentPageTitle,
            actions: actions
        )
    }

    public func present(
        relativeTo positioningView: NSView,
        currentPageURL: String?,
        currentPageTitle: String?,
        actions: ChromeExtensionToolbarActions
    ) {
        if isShown {
            close()
        }
        guard let hostWindow = positioningView.window else { return }

        self.anchorWindow = hostWindow
        self.anchorView = positioningView

        hostWindow.makeFirstResponder(nil)
        onWillPresent?()
        notificationCenter.post(
            name: .prismPopoverWillPresentTextInput,
            object: hostWindow
        )

        var boundActions = actions
        let closeHandler = actions.onRequestClose
        boundActions.onRequestClose = { [weak self] in
            self?.close()
            closeHandler()
        }

        let rootView = ChromeExtensionToolbarView(
            manager: manager,
            currentPageURL: currentPageURL,
            currentPageTitle: currentPageTitle,
            actions: boundActions,
            onMenuPresentationChanged: { [weak self] presenting in
                self?.isPresentingContextMenu = presenting
            }
        )

        let estimatedHeight = estimateContentHeight(
            currentPageURL: currentPageURL,
            currentPageTitle: currentPageTitle
        )
        let panelSize = NSSize(width: Self.defaultPanelWidth, height: estimatedHeight)
        self.currentPanelSize = panelSize

        let frame = computeCurrentFrame(for: positioningView, in: hostWindow, panelSize: panelSize)
        let createdPanel = ChromeExtensionFloatingPanel(contentRect: frame)
        createdPanel.appearance = hostWindow.effectiveAppearance

        let hostingView = IntelligenceSafeHostingView(rootView: rootView)
        hostingView.frame = NSRect(origin: .zero, size: frame.size)
        hostingView.autoresizingMask = [.width, .height]
        hostingView.layer?.backgroundColor = NSColor.clear.cgColor
        hostingView.layer?.cornerRadius = 12
        hostingView.layer?.masksToBounds = true
        createdPanel.contentView = hostingView

        hostWindow.addChildWindow(createdPanel, ordered: .above)
        createdPanel.level = .floating
        createdPanel.setFrame(frame, display: true)
        createdPanel.alphaValue = 1.0
        createdPanel.makeKeyAndOrderFront(nil)

        self.panel = createdPanel
        self.currentPanelFrame = frame
        self.isShown = true

        installDismissalAndTrackingMonitors(for: createdPanel, parentWindow: hostWindow)
    }

    public func repositionIfShown() {
        guard isShown,
              let panel,
              let hostWindow = anchorWindow,
              let anchor = anchorView
        else {
            return
        }
        panel.appearance = hostWindow.effectiveAppearance
        if panel.level != .floating {
            panel.level = .floating
        }
        let updated = computeCurrentFrame(for: anchor, in: hostWindow, panelSize: currentPanelSize)
        currentPanelFrame = updated
        panel.setFrame(updated, display: true)
    }

    public func close() {
        monitorBox.removeAll()
        isPresentingContextMenu = false

        let closingWindow = anchorWindow
        let wasShown = isShown

        if let panel {
            closingWindow?.removeChildWindow(panel)
            panel.orderOut(nil)
            panel.contentView = nil
        }

        self.panel = nil
        self.currentPanelFrame = nil
        self.anchorWindow = nil
        self.anchorView = nil
        self.isShown = false

        if wasShown {
            onDidClose?()
            notificationCenter.post(
                name: .prismPopoverDidCloseTextInput,
                object: closingWindow
            )
        }
    }

    @discardableResult
    public func handleEscapeKeyEvent() -> Bool {
        guard isShown, !isPresentingContextMenu, let panel else { return false }
        if let editor = panel.firstResponder as? NSTextView, editor.hasMarkedText() {
            return false
        }
        close()
        return true
    }

    @discardableResult
    public func handleMouseDownAtScreenPoint(_ screenPoint: NSPoint) -> Bool {
        guard isShown, !isPresentingContextMenu, let panel else { return false }
        if panel.frame.contains(screenPoint) {
            return false
        }
        if let anchorView, let hostWindow = anchorWindow {
            let anchorInWindow = anchorView.convert(anchorView.bounds, to: nil)
            let anchorInScreen = hostWindow.convertToScreen(anchorInWindow)
            if anchorInScreen.contains(screenPoint) {
                return false
            }
        }
        close()
        return true
    }

    // MARK: - Private Layout & Monitors

    private func estimateContentHeight(currentPageURL: String?, currentPageTitle: String?) -> CGFloat {
        var height: CGFloat = 44 // header
        height += 76 // footer (2 rows + padding)

        if manager.installState.isBusy {
            height += 48
        } else if case .failed = manager.installState {
            height += 52
        }

        let storePage: ChromeWebStorePageInfo?
        if let currentPageURL, !currentPageURL.isEmpty {
            storePage = ChromeExtensionManager.detectChromeWebStorePage(url: currentPageURL, title: currentPageTitle)
        } else {
            storePage = manager.detectedStorePage
        }
        if let storePage, manager.extensionRecord(forID: storePage.extensionID) == nil, !manager.installState.isBusy {
            height += 38
        }

        if manager.extensions.contains(where: { manager.requiresRestartToActivate($0) }) {
            height += 38
        }

        if manager.extensions.isEmpty {
            height += 62
        } else {
            let rowsHeight = CGFloat(manager.extensions.count) * 36 + 14
            height += min(248, rowsHeight)
        }

        return min(ChromeExtensionToolbarView.maxPanelHeight, max(180, height))
    }

    private func computeCurrentFrame(
        for anchorView: NSView,
        in hostWindow: NSWindow,
        panelSize: NSSize
    ) -> NSRect {
        let anchorInWindow = anchorView.convert(anchorView.bounds, to: nil)
        let anchorInScreen = hostWindow.convertToScreen(anchorInWindow)
        let visibleScreen = hostWindow.screen?.visibleFrame
            ?? NSScreen.main?.visibleFrame
            ?? hostWindow.frame
        return Self.computePanelFrame(
            anchorRectInScreen: anchorInScreen,
            windowFrameInScreen: hostWindow.frame,
            visibleScreenFrame: visibleScreen,
            panelSize: panelSize
        )
    }

    private func installDismissalAndTrackingMonitors(
        for panel: ChromeExtensionFloatingPanel,
        parentWindow: NSWindow
    ) {
        monitorBox.removeAll()

        let localClick = NSEvent.addLocalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        ) { [weak self] event in
            guard Thread.isMainThread else { return event }
            MainActor.assumeIsolated {
                guard let self else { return }
                if let eventWindow = event.window {
                    let typeName = String(describing: type(of: eventWindow))
                    if typeName.contains("Menu") {
                        return
                    }
                    let screenPoint = eventWindow.convertPoint(toScreen: event.locationInWindow)
                    _ = self.handleMouseDownAtScreenPoint(screenPoint)
                } else {
                    _ = self.handleMouseDownAtScreenPoint(NSEvent.mouseLocation)
                }
            }
            return event
        }
        monitorBox.addEventMonitor(localClick)

        let globalClick = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown]
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, !self.isPresentingContextMenu else { return }
                self.close()
            }
        }
        monitorBox.addEventMonitor(globalClick)

        let localEsc = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard event.keyCode == 53, Thread.isMainThread else { return event }
            let consumed = MainActor.assumeIsolated { () -> Bool in
                guard let self else { return false }
                return self.handleEscapeKeyEvent()
            }
            return consumed ? nil : event
        }
        monitorBox.addEventMonitor(localEsc)

        let systemCenter = NotificationCenter.default
        let resizeToken = systemCenter.addObserver(
            forName: NSWindow.didResizeNotification,
            object: parentWindow,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.repositionIfShown()
            }
        }
        monitorBox.addNotificationToken(resizeToken)

        let moveToken = systemCenter.addObserver(
            forName: NSWindow.didMoveNotification,
            object: parentWindow,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.repositionIfShown()
            }
        }
        monitorBox.addNotificationToken(moveToken)

        let closeToken = systemCenter.addObserver(
            forName: NSWindow.willCloseNotification,
            object: parentWindow,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.close()
            }
        }
        monitorBox.addNotificationToken(closeToken)

        let resignAppToken = systemCenter.addObserver(
            forName: NSApplication.didResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, !self.isPresentingContextMenu else { return }
                self.close()
            }
        }
        monitorBox.addNotificationToken(resignAppToken)
    }
}
