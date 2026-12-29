import AppKit
import Combine
import CoreImage
import Foundation
import SwiftUI
import UniformTypeIdentifiers

// ============================================================================
// Project Prism for macOS — Page QR Code Borderless Floating Panel Controller
// ============================================================================
// Arrowless borderless child `NSPanel` (`isReleasedWhenClosed = false`)
// matching `AiToolboxFloatingPanelController` conventions. Generates crisp
// nearest-neighbor 200×200 QR codes via native `CoreImage` (`CIQRCodeGenerator`),
// displays the page URL, supports one-click Copy URL and real `NSSavePanel`
// PNG export (zero fake success), adapts to light/dark themes and four UI
// languages, and dismisses cleanly on Esc or outside click.

// MARK: - CoreImage Crisp QR Code Generator

/// Pure native macOS `CoreImage` (`CIQRCodeGenerator`) QR code renderer using
/// nearest-neighbor upscaling so module edges remain razor-sharp at 200×200 px.
public enum PageQRCodeGenerator: Sendable {
    public static let defaultPixelSize: Int = 200
    public static let defaultCorrectionLevel: String = "M"
    public static let maxPayloadUTF8Bytes: Int = 2_953

    /// Renders a crisp nearest-neighbor QR code `NSImage` at the exact requested pixel size
    /// (default `200 × 200`) with a pure white quiet zone so mobile scanners read it reliably
    /// in both light and dark themes.
    public static func generateImage(
        for urlString: String,
        size: CGSize = CGSize(width: defaultPixelSize, height: defaultPixelSize),
        correctionLevel: String = defaultCorrectionLevel
    ) -> NSImage? {
        guard let cgImage = generateCGImage(
            for: urlString,
            pixelWidth: max(1, Int(round(size.width))),
            pixelHeight: max(1, Int(round(size.height))),
            correctionLevel: correctionLevel
        ) else {
            return nil
        }

        let imageSize = NSSize(width: cgImage.width, height: cgImage.height)
        return NSImage(cgImage: cgImage, size: imageSize)
    }

    /// Generates genuine PNG binary data for `urlString` at `size` (default `200 × 200`).
    public static func generatePNGData(
        for urlString: String,
        size: CGSize = CGSize(width: defaultPixelSize, height: defaultPixelSize),
        correctionLevel: String = defaultCorrectionLevel
    ) -> Data? {
        guard let cgImage = generateCGImage(
            for: urlString,
            pixelWidth: max(1, Int(round(size.width))),
            pixelHeight: max(1, Int(round(size.height))),
            correctionLevel: correctionLevel
        ) else {
            return nil
        }

        let rep = NSBitmapImageRep(cgImage: cgImage)
        rep.size = NSSize(width: cgImage.width, height: cgImage.height)
        return rep.representation(using: .png, properties: [:])
    }

    /// Builds a filesystem-safe default PNG filename for `NSSavePanel`.
    public static func suggestedFilename(for pageTitle: String, urlString: String) -> String {
        let host = URL(string: urlString)?.host
        let rawBase = [host, pageTitle]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first(where: { !$0.isEmpty }) ?? "page"

        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_."))
        let sanitizedScalars = rawBase.unicodeScalars.map { scalar -> Character in
            allowed.contains(scalar) ? Character(scalar) : "-"
        }
        let collapsed = String(sanitizedScalars)
            .replacingOccurrences(of: "--", with: "-")
            .trimmingCharacters(in: CharacterSet(charactersIn: "-."))
        let stem = collapsed.isEmpty ? "page" : String(collapsed.prefix(48))
        return "qrcode-\(stem).png"
    }

    private static func generateCGImage(
        for urlString: String,
        pixelWidth: Int,
        pixelHeight: Int,
        correctionLevel: String
    ) -> CGImage? {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let payloadData = trimmed.data(using: .utf8),
              !payloadData.isEmpty,
              payloadData.count <= maxPayloadUTF8Bytes,
              pixelWidth >= 32,
              pixelHeight >= 32
        else {
            return nil
        }

        guard let filter = CIFilter(name: "CIQRCodeGenerator") else {
            return nil
        }
        filter.setValue(payloadData, forKey: "inputMessage")
        filter.setValue(correctionLevel, forKey: "inputCorrectionLevel")

        guard let outputImage = filter.outputImage else {
            return nil
        }

        let extent = outputImage.extent.integral
        guard extent.width > 0, extent.height > 0 else {
            return nil
        }

        let ciContext = CIContext(options: [.cacheIntermediates: false])
        guard let rawQRCodeCGImage = ciContext.createCGImage(outputImage, from: extent) else {
            return nil
        }

        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue
        guard let cgContext = CGContext(
            data: nil,
            width: pixelWidth,
            height: pixelHeight,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            return nil
        }

        // Pure white background + quiet zone so scanners work seamlessly on dark surfaces.
        cgContext.setFillColor(CGColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 1.0))
        cgContext.fill(CGRect(x: 0, y: 0, width: pixelWidth, height: pixelHeight))

        // Crisp nearest-neighbor scaling without interpolation blur.
        cgContext.interpolationQuality = .none
        cgContext.setShouldAntialias(false)

        let minSide = min(pixelWidth, pixelHeight)
        let quietZone = max(8, Int(round(Double(minSide) * 0.06)))
        let availableSide = max(1, minSide - quietZone * 2)

        let moduleCount = max(Int(extent.width), Int(extent.height))
        let integerScale = max(1, availableSide / max(1, moduleCount))
        let drawSide: CGFloat
        if moduleCount * integerScale >= Int(Double(availableSide) * 0.72) {
            drawSide = CGFloat(moduleCount * integerScale)
        } else {
            drawSide = CGFloat(availableSide)
        }

        let drawRect = CGRect(
            x: floor((CGFloat(pixelWidth) - drawSide) * 0.5),
            y: floor((CGFloat(pixelHeight) - drawSide) * 0.5),
            width: drawSide,
            height: drawSide
        )
        cgContext.draw(rawQRCodeCGImage, in: drawRect)

        return cgContext.makeImage()
    }
}

// MARK: - Borderless Floating NSPanel

/// Arrowless borderless child `NSPanel` for displaying the current page's QR code.
@MainActor
public final class PageQRCodeFloatingPanel: NSPanel {
    public init(contentRect: NSRect) {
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
        becomesKeyOnlyIfNeeded = false
        animationBehavior = .utilityWindow
        collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary, .transient]
    }

    public override var canBecomeKey: Bool { true }
    public override var canBecomeMain: Bool { false }
}

// MARK: - Non-Isolated RAII Monitor Box

private final class QRCodePanelMonitorBox: @unchecked Sendable {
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

// MARK: - Localization Strings

private enum QRCodePopoverStrings {
    static func title(_ lang: PrismLanguage) -> String {
        switch lang {
        case .zhHant: return "掃描 QR 圖碼"
        case .zhHans: return "扫描二维码"
        case .english: return "Scan QR Code"
        case .japanese: return "QR コードをスキャン"
        }
    }

    static func copyURL(_ lang: PrismLanguage) -> String {
        switch lang {
        case .zhHant: return "複製網址"
        case .zhHans: return "复制网址"
        case .english: return "Copy URL"
        case .japanese: return "URL をコピー"
        }
    }

    static func copied(_ lang: PrismLanguage) -> String {
        switch lang {
        case .zhHant: return "已複製"
        case .zhHans: return "已复制"
        case .english: return "Copied"
        case .japanese: return "コピー済み"
        }
    }

    static func downloadPNG(_ lang: PrismLanguage) -> String {
        switch lang {
        case .zhHant: return "下載 PNG"
        case .zhHans: return "下载 PNG"
        case .english: return "Download PNG"
        case .japanese: return "PNG をダウンロード"
        }
    }

    static func saved(_ lang: PrismLanguage) -> String {
        switch lang {
        case .zhHant: return "已儲存 PNG"
        case .zhHans: return "已保存 PNG"
        case .english: return "Saved PNG"
        case .japanese: return "PNG を保存しました"
        }
    }

    static func unavailable(_ lang: PrismLanguage) -> String {
        switch lang {
        case .zhHant: return "無法為此網址產生 QR 圖碼"
        case .zhHans: return "无法为此网址生成二维码"
        case .english: return "Unable to generate QR code for this URL"
        case .japanese: return "この URL の QR コードを生成できません"
        }
    }

    static func saveFailed(_ lang: PrismLanguage) -> String {
        switch lang {
        case .zhHant: return "儲存 PNG 失敗"
        case .zhHans: return "保存 PNG 失败"
        case .english: return "Failed to save PNG"
        case .japanese: return "PNG の保存に失敗しました"
        }
    }

    static func closeHelp(_ lang: PrismLanguage) -> String {
        switch lang {
        case .zhHant: return "關閉"
        case .zhHans: return "关闭"
        case .english: return "Close"
        case .japanese: return "閉じる"
        }
    }
}

// MARK: - QR Code Floating Panel Controller

/// Presents an arrowless borderless child `NSPanel` displaying a crisp 200×200 QR code
/// for the active webpage with one-click Copy URL and real `NSSavePanel` PNG download.
@MainActor
public final class PageQRCodePopoverController: NSObject, ObservableObject {
    public static let defaultPanelSize = NSSize(width: 284, height: 364)
    public static let qrImageSize = CGSize(width: 200, height: 200)
    public static let verticalAnchorGap: CGFloat = 8
    public static let windowInset: CGFloat = 12
    public static let screenMargin: CGFloat = 10

    @Published public private(set) var isShown: Bool = false
    @Published public private(set) var currentURLString: String = ""
    @Published public private(set) var currentPageTitle: String = ""
    @Published public private(set) var didCopyURLRecently: Bool = false
    @Published public private(set) var lastSavedFileURL: URL?
    @Published public private(set) var lastErrorMessage: String?

    /// Inspectable live borderless `NSPanel` while presented.
    public private(set) var panel: PageQRCodeFloatingPanel?
    /// Most recently computed panel frame in macOS screen coordinates.
    public private(set) var currentPanelFrame: NSRect?
    /// Rendered 200×200 crisp nearest-neighbor QR code `NSImage` for the current URL.
    public private(set) var qrImage: NSImage?
    /// Active UI language snapshot used to render labels.
    public private(set) var activeLanguage: PrismLanguage = PrismL10n.currentLanguage

    /// Called right before presenting so host windows can release Live CEF focus.
    public var onWillPresent: (@MainActor () -> Void)?
    /// Called immediately after the floating panel closes.
    public var onDidClose: (@MainActor () -> Void)?
    /// Called after `copyCurrentURL()` genuinely writes to the pasteboard.
    public var onDidCopyURL: (@MainActor (String) -> Void)?
    /// Called after `downloadPNG()` genuinely writes PNG bytes to disk.
    public var onDidSavePNG: (@MainActor (URL) -> Void)?

    /// Optional destination URL provider for deterministic unit testing without blocking modal GUI.
    /// When `nil` (default production behavior), `downloadPNG()` presents a native `NSSavePanel`.
    public var savePanelDestinationProvider: (@MainActor (_ suggestedFilename: String, _ parentWindow: NSWindow?) -> URL?)?
    /// Optional pasteboard writer hook for deterministic unit testing.
    /// When `nil` (default production behavior), writes directly to `NSPasteboard.general`.
    public var pasteboardWriter: (@MainActor (String) -> Bool)?

    private let notificationCenter: NotificationCenter
    private let monitorBox: QRCodePanelMonitorBox
    private weak var parentWindow: NSWindow?
    private weak var anchorView: NSView?
    private var explicitAnchorPointInView: NSPoint?
    private var explicitAnchorRectInScreen: NSRect?
    private var panelSize: NSSize = PageQRCodePopoverController.defaultPanelSize
    private var isPresentingSavePanel: Bool = false

    public init(notificationCenter: NotificationCenter = .default) {
        self.notificationCenter = notificationCenter
        self.monitorBox = QRCodePanelMonitorBox(notificationCenter: .default)
        super.init()
    }

    // MARK: - Geometry

    /// Computes an in-window clamped floating frame in screen coordinates.
    public static func computePanelFrame(
        anchorRectInScreen: NSRect?,
        windowFrameInScreen: NSRect,
        visibleScreenFrame: NSRect,
        panelSize: NSSize = PageQRCodePopoverController.defaultPanelSize
    ) -> NSRect {
        let inset = Self.windowInset
        let leftLimit = max(windowFrameInScreen.minX + inset, visibleScreenFrame.minX + inset)
        let rightLimit = min(windowFrameInScreen.maxX - inset, visibleScreenFrame.maxX - inset)
        let minY = max(windowFrameInScreen.minY + inset, visibleScreenFrame.minY + Self.screenMargin)
        let maxOriginY = max(
            minY,
            min(windowFrameInScreen.maxY - inset, visibleScreenFrame.maxY - Self.screenMargin) - panelSize.height
        )

        let idealOriginX: CGFloat
        let idealOriginY: CGFloat

        if let anchor = anchorRectInScreen {
            idealOriginX = anchor.midX - panelSize.width * 0.5
            let belowY = anchor.minY - Self.verticalAnchorGap - panelSize.height
            if belowY >= minY {
                idealOriginY = belowY
            } else {
                idealOriginY = anchor.maxY + Self.verticalAnchorGap
            }
        } else {
            idealOriginX = windowFrameInScreen.midX - panelSize.width * 0.5
            idealOriginY = windowFrameInScreen.maxY - inset - panelSize.height - 64
        }

        let maxOriginX = max(leftLimit, rightLimit - panelSize.width)
        let clampedX = min(max(idealOriginX, leftLimit), maxOriginX)
        let clampedY = min(max(idealOriginY, minY), maxOriginY)

        return NSRect(
            x: floor(clampedX),
            y: floor(clampedY),
            width: panelSize.width,
            height: panelSize.height
        )
    }

    // MARK: - Presentation Lifecycle

    /// Presents the QR code floating card anchored relative to `anchorView` (optionally at `pointInView`).
    public func present(
        forURL urlString: String,
        pageTitle: String = "",
        relativeTo anchorView: NSView,
        at pointInView: NSPoint? = nil,
        panelSize: NSSize = PageQRCodePopoverController.defaultPanelSize,
        language: PrismLanguage? = nil
    ) {
        guard let hostWindow = anchorView.window else { return }
        self.anchorView = anchorView
        self.explicitAnchorPointInView = pointInView
        self.explicitAnchorRectInScreen = nil
        presentInternal(
            forURL: urlString,
            pageTitle: pageTitle,
            in: hostWindow,
            panelSize: panelSize,
            language: language ?? PrismL10n.currentLanguage
        )
    }

    /// Presents the QR code floating card attached to `parentWindow` at `anchorRectInScreen` (or centered near top).
    public func present(
        forURL urlString: String,
        pageTitle: String = "",
        in parentWindow: NSWindow,
        anchorRectInScreen: NSRect? = nil,
        panelSize: NSSize = PageQRCodePopoverController.defaultPanelSize,
        language: PrismLanguage? = nil
    ) {
        self.anchorView = nil
        self.explicitAnchorPointInView = nil
        self.explicitAnchorRectInScreen = anchorRectInScreen
        presentInternal(
            forURL: urlString,
            pageTitle: pageTitle,
            in: parentWindow,
            panelSize: panelSize,
            language: language ?? PrismL10n.currentLanguage
        )
    }

    private func presentInternal(
        forURL urlString: String,
        pageTitle: String,
        in hostWindow: NSWindow,
        panelSize: NSSize,
        language: PrismLanguage
    ) {
        let savedAnchorView = anchorView
        let savedAnchorPoint = explicitAnchorPointInView
        let savedAnchorRect = explicitAnchorRectInScreen

        if isShown {
            close()
        }

        self.parentWindow = hostWindow
        self.anchorView = savedAnchorView
        self.explicitAnchorPointInView = savedAnchorPoint
        self.explicitAnchorRectInScreen = savedAnchorRect
        self.panelSize = panelSize
        self.activeLanguage = language

        let trimmedURL = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        self.currentURLString = trimmedURL
        self.currentPageTitle = pageTitle
        self.didCopyURLRecently = false
        self.lastSavedFileURL = nil
        self.lastErrorMessage = nil
        self.qrImage = PageQRCodeGenerator.generateImage(for: trimmedURL, size: Self.qrImageSize)

        onWillPresent?()
        hostWindow.makeFirstResponder(nil)
        notificationCenter.post(
            name: .prismPopoverWillPresentTextInput,
            object: hostWindow
        )

        let frame = computeCurrentFrame(in: hostWindow, panelSize: panelSize)
        let createdPanel = PageQRCodeFloatingPanel(contentRect: frame)
        createdPanel.appearance = hostWindow.effectiveAppearance

        let rootView = PageQRCodeCardView(
            controller: self,
            qrImage: qrImage,
            language: language,
            onCopyURL: { [weak self] in
                _ = self?.copyCurrentURL()
            },
            onDownloadPNG: { [weak self] in
                _ = self?.downloadPNG()
            },
            onClose: { [weak self] in
                self?.close()
            }
        )
        let hostingView = IntelligenceSafeHostingView(rootView: rootView)
        hostingView.frame = NSRect(origin: .zero, size: frame.size)
        hostingView.autoresizingMask = [.width, .height]
        hostingView.wantsLayer = true
        hostingView.layer?.backgroundColor = NSColor.clear.cgColor
        hostingView.layer?.cornerRadius = 14
        hostingView.layer?.masksToBounds = true
        createdPanel.contentView = hostingView

        hostWindow.addChildWindow(createdPanel, ordered: .above)
        createdPanel.setFrame(frame, display: true)
        createdPanel.alphaValue = 1.0
        createdPanel.makeKeyAndOrderFront(nil)

        self.panel = createdPanel
        self.currentPanelFrame = frame
        self.isShown = true

        installDismissalAndTrackingMonitors(for: createdPanel, parentWindow: hostWindow)
    }

    /// Recomputes panel geometry and refreshes appearance when parent window moves, resizes, or changes theme.
    public func repositionIfShown() {
        guard isShown,
              let panel,
              let hostWindow = parentWindow
        else {
            return
        }
        panel.appearance = hostWindow.effectiveAppearance
        let updated = computeCurrentFrame(in: hostWindow, panelSize: panelSize)
        currentPanelFrame = updated
        panel.setFrame(updated, display: true)
    }

    /// Copies `currentURLString` to the macOS pasteboard. Returns `true` only when the write succeeds.
    @discardableResult
    public func copyCurrentURL() -> Bool {
        let trimmed = currentURLString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }

        let succeeded: Bool
        if let pasteboardWriter {
            succeeded = pasteboardWriter(trimmed)
        } else {
            let pasteboard = NSPasteboard.general
            pasteboard.clearContents()
            succeeded = pasteboard.setString(trimmed, forType: .string)
        }

        if succeeded {
            didCopyURLRecently = true
            lastErrorMessage = nil
            onDidCopyURL?(trimmed)
        }
        return succeeded
    }

    /// Exports the generated QR code PNG to disk via `NSSavePanel` (or injected provider in tests).
    /// Zero fake success: returns `nil` if QR generation fails, the user cancels, or disk I/O fails.
    @discardableResult
    public func downloadPNG() -> URL? {
        let urlSnapshot = currentURLString.trimmingCharacters(in: .whitespacesAndNewlines)
        let titleSnapshot = currentPageTitle
        guard !urlSnapshot.isEmpty,
              let pngData = PageQRCodeGenerator.generatePNGData(for: urlSnapshot, size: Self.qrImageSize)
        else {
            lastErrorMessage = QRCodePopoverStrings.unavailable(activeLanguage)
            return nil
        }

        let suggestedName = PageQRCodeGenerator.suggestedFilename(for: titleSnapshot, urlString: urlSnapshot)
        let hostWindow = parentWindow ?? panel

        isPresentingSavePanel = true
        defer { isPresentingSavePanel = false }

        let destinationURL: URL?
        if let savePanelDestinationProvider {
            destinationURL = savePanelDestinationProvider(suggestedName, hostWindow)
        } else {
            let savePanel = NSSavePanel()
            savePanel.allowedContentTypes = [.png]
            savePanel.canCreateDirectories = true
            savePanel.isExtensionHidden = false
            savePanel.nameFieldStringValue = suggestedName
            let response = savePanel.runModal()
            destinationURL = (response == .OK) ? savePanel.url : nil
        }

        // User cancelled the save dialog — do not treat as an error or fake success.
        guard let destinationURL else {
            return nil
        }

        do {
            try pngData.write(to: destinationURL, options: [.atomic])
            lastSavedFileURL = destinationURL
            lastErrorMessage = nil
            onDidSavePNG?(destinationURL)
            return destinationURL
        } catch {
            lastSavedFileURL = nil
            lastErrorMessage = "\(QRCodePopoverStrings.saveFailed(activeLanguage)): \(error.localizedDescription)"
            return nil
        }
    }

    /// Closes the floating QR code panel cleanly and tears down all monitors and child-window links.
    public func close() {
        monitorBox.removeAll()

        let closingHostWindow = parentWindow
        let wasShown = isShown

        if let panel {
            closingHostWindow?.removeChildWindow(panel)
            panel.makeFirstResponder(nil)
            panel.orderOut(nil)
            panel.contentView = nil
            panel.close()
        }

        self.panel = nil
        self.currentPanelFrame = nil
        self.parentWindow = nil
        self.anchorView = nil
        self.explicitAnchorPointInView = nil
        self.explicitAnchorRectInScreen = nil
        self.isShown = false

        if wasShown {
            notificationCenter.post(
                name: .prismPopoverDidCloseTextInput,
                object: closingHostWindow
            )
            onDidClose?()
        }
    }

    /// Testable Esc key handler closing the panel when active.
    @discardableResult
    public func handleEscapeKeyEvent() -> Bool {
        guard isShown, !isPresentingSavePanel else { return false }
        close()
        return true
    }

    /// Testable outside-click evaluator closing the panel when `screenPoint` falls outside the panel frame.
    @discardableResult
    public func handleMouseDownAtScreenPoint(_ screenPoint: NSPoint) -> Bool {
        guard isShown, !isPresentingSavePanel, let panel else { return false }
        if panel.frame.contains(screenPoint) {
            return false
        }
        close()
        return true
    }

    // MARK: - Private Geometry & Monitors

    private func computeCurrentFrame(in hostWindow: NSWindow, panelSize: NSSize) -> NSRect {
        let visibleScreen = hostWindow.screen?.visibleFrame
            ?? NSScreen.main?.visibleFrame
            ?? hostWindow.frame

        let anchorRect: NSRect?
        if let explicitAnchorRectInScreen {
            anchorRect = explicitAnchorRectInScreen
        } else if let anchorView {
            let rectInView: NSRect
            if let point = explicitAnchorPointInView {
                rectInView = NSRect(x: point.x, y: point.y, width: 1, height: 1)
            } else {
                rectInView = anchorView.bounds
            }
            let rectInWindow = anchorView.convert(rectInView, to: nil)
            anchorRect = hostWindow.convertToScreen(rectInWindow)
        } else {
            anchorRect = nil
        }

        return Self.computePanelFrame(
            anchorRectInScreen: anchorRect,
            windowFrameInScreen: hostWindow.frame,
            visibleScreenFrame: visibleScreen,
            panelSize: panelSize
        )
    }

    private func installDismissalAndTrackingMonitors(
        for panel: PageQRCodeFloatingPanel,
        parentWindow: NSWindow
    ) {
        monitorBox.removeAll()

        let localClick = NSEvent.addLocalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        ) { [weak self] event in
            guard Thread.isMainThread else { return event }
            MainActor.assumeIsolated {
                guard let self else { return }
                let screenPoint: NSPoint
                if let eventWindow = event.window {
                    screenPoint = eventWindow.convertPoint(toScreen: event.locationInWindow)
                } else {
                    screenPoint = NSEvent.mouseLocation
                }
                _ = self.handleMouseDownAtScreenPoint(screenPoint)
            }
            return event
        }
        monitorBox.addEventMonitor(localClick)

        let globalClick = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown]
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, !self.isPresentingSavePanel else { return }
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
            queue: nil
        ) { [weak self] _ in
            if Thread.isMainThread {
                MainActor.assumeIsolated { self?.repositionIfShown() }
            } else {
                DispatchQueue.main.async {
                    MainActor.assumeIsolated { self?.repositionIfShown() }
                }
            }
        }
        monitorBox.addNotificationToken(resizeToken)

        let moveToken = systemCenter.addObserver(
            forName: NSWindow.didMoveNotification,
            object: parentWindow,
            queue: nil
        ) { [weak self] _ in
            if Thread.isMainThread {
                MainActor.assumeIsolated { self?.repositionIfShown() }
            } else {
                DispatchQueue.main.async {
                    MainActor.assumeIsolated { self?.repositionIfShown() }
                }
            }
        }
        monitorBox.addNotificationToken(moveToken)

        let closeToken = systemCenter.addObserver(
            forName: NSWindow.willCloseNotification,
            object: parentWindow,
            queue: nil
        ) { [weak self] _ in
            if Thread.isMainThread {
                MainActor.assumeIsolated { self?.close() }
            } else {
                DispatchQueue.main.async {
                    MainActor.assumeIsolated { self?.close() }
                }
            }
        }
        monitorBox.addNotificationToken(closeToken)

        let resignAppToken = systemCenter.addObserver(
            forName: NSApplication.didResignActiveNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    guard let self, !self.isPresentingSavePanel else { return }
                    self.close()
                }
            } else {
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let self, !self.isPresentingSavePanel else { return }
                        self.close()
                    }
                }
            }
        }
        monitorBox.addNotificationToken(resignAppToken)
    }
}

// MARK: - SwiftUI Card View (Light / Dark Theme Adaptive)

private struct PageQRCodeCardView: View {
    @ObservedObject var controller: PageQRCodePopoverController
    let qrImage: NSImage?
    let language: PrismLanguage
    let onCopyURL: () -> Void
    let onDownloadPNG: () -> Void
    let onClose: () -> Void

    @Environment(\.colorScheme) private var colorScheme

    private var surfaceBackground: Color {
        colorScheme == .dark
            ? Color(red: 0.145, green: 0.153, blue: 0.173)
            : Color(red: 0.985, green: 0.986, blue: 0.992)
    }

    private var surfaceBorder: Color {
        colorScheme == .dark
            ? Color.white.opacity(0.12)
            : Color.black.opacity(0.10)
    }

    private var urlFieldBackground: Color {
        colorScheme == .dark
            ? Color.white.opacity(0.06)
            : Color.black.opacity(0.045)
    }

    var body: some View {
        VStack(spacing: 12) {
            // Header
            HStack(spacing: 8) {
                Image(systemName: "qrcode")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.secondary)
                Text(QRCodePopoverStrings.title(language))
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.primary)
                Spacer()
                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 22, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(QRCodePopoverStrings.closeHelp(language))
            }

            // Crisp 200×200 QR Code Container
            ZStack {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color.white)
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(Color.black.opacity(0.08), lineWidth: 1)
                    )

                if let qrImage {
                    Image(nsImage: qrImage)
                        .interpolation(.none)
                        .resizable()
                        .frame(width: 200, height: 200)
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                } else {
                    VStack(spacing: 6) {
                        Image(systemName: "exclamationmark.triangle")
                            .font(.system(size: 22))
                            .foregroundStyle(.secondary)
                        Text(QRCodePopoverStrings.unavailable(language))
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 12)
                    }
                    .frame(width: 200, height: 200)
                }
            }
            .frame(width: 212, height: 212)

            // Current Page URL Display
            Text(controller.currentURLString)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(urlFieldBackground)
                )

            // Action Buttons: Copy URL + Download PNG
            HStack(spacing: 8) {
                Button(action: onCopyURL) {
                    HStack(spacing: 5) {
                        Image(systemName: controller.didCopyURLRecently ? "checkmark" : "doc.on.doc")
                            .font(.system(size: 11, weight: .medium))
                        Text(
                            controller.didCopyURLRecently
                                ? QRCodePopoverStrings.copied(language)
                                : QRCodePopoverStrings.copyURL(language)
                        )
                        .font(.system(size: 12, weight: .medium))
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 6)
                }
                .buttonStyle(.bordered)
                .disabled(controller.currentURLString.isEmpty)

                Button(action: onDownloadPNG) {
                    HStack(spacing: 5) {
                        Image(systemName: "arrow.down.circle")
                            .font(.system(size: 11, weight: .medium))
                        Text(QRCodePopoverStrings.downloadPNG(language))
                            .font(.system(size: 12, weight: .medium))
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 6)
                }
                .buttonStyle(.borderedProminent)
                .disabled(qrImage == nil)
            }

            if let errorMessage = controller.lastErrorMessage, !errorMessage.isEmpty {
                Text(errorMessage)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.red)
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else if controller.lastSavedFileURL != nil {
                Text(QRCodePopoverStrings.saved(language))
                    .font(.system(size: 10.5))
                    .foregroundStyle(.green)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(surfaceBackground)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(surfaceBorder, lineWidth: 1)
        )
    }
}
