import AppKit
import Foundation
import PrismAppCore
import Testing

@Suite("Brave Page Context Menu & QR Code Floating Panel Tests", .serialized)
@MainActor
struct BravePageContextMenuTests {

    // MARK: - Helpers

    private func item(
        withID id: PrismPageContextMenuItemIdentifier,
        in menu: NSMenu
    ) -> NSMenuItem? {
        menu.items.first { $0.identifier == id.itemIdentifier }
    }

    private func createTemporaryPNGFile(width: Int = 32, height: Int = 32) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("prism-ctx-menu-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let fileURL = dir.appendingPathComponent("bitwarden-icon.png")

        let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: width,
            pixelsHigh: height,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        )
        let bitmap = try #require(rep)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
        NSColor.systemBlue.setFill()
        NSBezierPath(rect: NSRect(x: 0, y: 0, width: width, height: height)).fill()
        NSGraphicsContext.restoreGraphicsState()

        let pngData = try #require(bitmap.representation(using: .png, properties: [:]))
        try pngData.write(to: fileURL, options: .atomic)
        return fileURL
    }

    // MARK: - 1. Standard Page Context Menu (Brave 1:1 Layout & Localization)

    @Test("Standard page menu matches Brave layout, enforces Back/Forward enablement, localizes across 4 languages, and forwards Inspect coordinates")
    func standardPageMenuStructureLocalizationAndInspectCoordinates() throws {
        let controller = BravePageContextMenuController(
            languageProvider: { .zhHant },
            searchEngineNameProvider: { "Google" },
            extensionIconPathResolver: { _, _ in nil }
        )

        var backCalled = false
        var forwardCalled = false
        var reloadCalled = false
        var saveAsCalled = false
        var printCalled = false
        var copiedPageURL: String?
        var qrRequest: (String, String)?
        var translateRequest: (String, PrismLanguage)?
        var viewSourceURL: String?
        var inspectPoint: CGPoint?

        let actions = PrismPageContextMenuActions(
            onGoBack: { backCalled = true },
            onGoForward: { forwardCalled = true },
            onReload: { reloadCalled = true },
            onSavePageAs: { saveAsCalled = true },
            onPrint: { printCalled = true },
            onCopyPageLink: { copiedPageURL = $0 },
            onCreateQRCode: { qrRequest = ($0, $1) },
            onTranslatePage: { translateRequest = ($0, $1) },
            onViewPageSource: { viewSourceURL = $0 },
            onInspectElement: { inspectPoint = $0 }
        )

        let clickPoint = CGPoint(x: 412, y: 268)
        let request = PrismPageContextMenuRequest(
            pointInView: clickPoint,
            pageURL: "https://developer.apple.com/documentation",
            pageTitle: "Apple Developer Documentation",
            canGoBack: true,
            canGoForward: false
        )

        #expect(BravePageContextMenuController.classifyContext(for: request) == .page)

        let menu = controller.buildMenu(for: request, actions: actions, language: .zhHant)
        #expect(menu.autoenablesItems == false)

        // Exact Brave Figure 1 order including separators:
        // [Back, Forward, Reload, ---, Save As…, Print…, ---, Copy Page Link, Create QR Code, ---, Translate, ---, View Page Source, Inspect]
        let summary: [String] = menu.items.map { item in
            item.isSeparatorItem ? "---" : (item.identifier?.rawValue ?? item.title)
        }
        #expect(summary == [
            PrismPageContextMenuItemIdentifier.back.rawValue,
            PrismPageContextMenuItemIdentifier.forward.rawValue,
            PrismPageContextMenuItemIdentifier.reload.rawValue,
            "---",
            PrismPageContextMenuItemIdentifier.savePageAs.rawValue,
            PrismPageContextMenuItemIdentifier.print.rawValue,
            "---",
            PrismPageContextMenuItemIdentifier.copyPageLink.rawValue,
            PrismPageContextMenuItemIdentifier.createQRCode.rawValue,
            "---",
            PrismPageContextMenuItemIdentifier.translatePage.rawValue,
            "---",
            PrismPageContextMenuItemIdentifier.viewPageSource.rawValue,
            PrismPageContextMenuItemIdentifier.inspectElement.rawValue,
        ])

        let backItem = try #require(item(withID: .back, in: menu))
        let forwardItem = try #require(item(withID: .forward, in: menu))
        let reloadItem = try #require(item(withID: .reload, in: menu))
        let saveItem = try #require(item(withID: .savePageAs, in: menu))
        let printItem = try #require(item(withID: .print, in: menu))
        let copyLinkItem = try #require(item(withID: .copyPageLink, in: menu))
        let qrItem = try #require(item(withID: .createQRCode, in: menu))
        let translateItem = try #require(item(withID: .translatePage, in: menu))
        let sourceItem = try #require(item(withID: .viewPageSource, in: menu))
        let inspectItem = try #require(item(withID: .inspectElement, in: menu))

        #expect(backItem.title == "上一頁")
        #expect(backItem.isEnabled == true)
        #expect(forwardItem.title == "下一頁")
        #expect(forwardItem.isEnabled == false)
        #expect(reloadItem.title == "重新載入")
        #expect(saveItem.title == "另存為…")
        #expect(printItem.title == "列印…")
        #expect(copyLinkItem.title == "複製頁面連結")
        #expect(qrItem.title == "為這個頁面建立 QR 圖碼")
        #expect(translateItem.title == "翻譯成中文（繁體）")
        #expect(sourceItem.title == "檢視網頁原始碼")
        #expect(inspectItem.title == "檢查")

        // Trigger all enabled items and verify disabled Forward item is blocked.
        #expect(controller.triggerItem(backItem) == true)
        #expect(controller.triggerItem(forwardItem) == false)
        #expect(controller.triggerItem(reloadItem) == true)
        #expect(controller.triggerItem(saveItem) == true)
        #expect(controller.triggerItem(printItem) == true)
        #expect(controller.triggerItem(copyLinkItem) == true)
        #expect(controller.triggerItem(qrItem) == true)
        #expect(controller.triggerItem(translateItem) == true)
        #expect(controller.triggerItem(sourceItem) == true)
        #expect(controller.triggerItem(inspectItem) == true)

        #expect(backCalled == true)
        #expect(forwardCalled == false)
        #expect(reloadCalled == true)
        #expect(saveAsCalled == true)
        #expect(printCalled == true)
        #expect(copiedPageURL == "https://developer.apple.com/documentation")
        #expect(qrRequest?.0 == "https://developer.apple.com/documentation")
        #expect(qrRequest?.1 == "Apple Developer Documentation")
        #expect(translateRequest?.0 == "https://developer.apple.com/documentation")
        #expect(translateRequest?.1 == .zhHant)
        #expect(viewSourceURL == "https://developer.apple.com/documentation")
        #expect(inspectPoint == clickPoint)

        // Verify dynamic 4-language translate & inspect labels.
        let zhHansMenu = controller.buildMenu(for: request, actions: actions, language: .zhHans)
        #expect(item(withID: .translatePage, in: zhHansMenu)?.title == "翻译成中文（简体）")
        #expect(item(withID: .inspectElement, in: zhHansMenu)?.title == "检查")

        let enMenu = controller.buildMenu(for: request, actions: actions, language: .english)
        #expect(item(withID: .translatePage, in: enMenu)?.title == "Translate to English")
        #expect(item(withID: .createQRCode, in: enMenu)?.title == "Create QR Code for This Page")
        #expect(item(withID: .inspectElement, in: enMenu)?.title == "Inspect")

        let jaMenu = controller.buildMenu(for: request, actions: actions, language: .japanese)
        #expect(item(withID: .translatePage, in: jaMenu)?.title == "日本語に翻訳")
        #expect(item(withID: .inspectElement, in: jaMenu)?.title == "検証")
    }

    // MARK: - 2. Link Context Adaptation (Including Linked Image)

    @Test("Link context adapts menu to Open in New Tab / New Window / Private Window / Copy Link Address and includes Image actions when clicking linked image")
    func linkContextMenuAdaptation() throws {
        let controller = BravePageContextMenuController(
            languageProvider: { .zhHant },
            extensionIconPathResolver: { _, _ in nil }
        )

        var newTabURL: String?
        var newWindowURL: String?
        var privateWindowURL: String?
        var copiedLink: String?
        var savedImage: String?
        var inspectedPoint: CGPoint?

        let actions = PrismPageContextMenuActions(
            onInspectElement: { inspectedPoint = $0 },
            onOpenLinkInNewTab: { newTabURL = $0 },
            onOpenLinkInNewWindow: { newWindowURL = $0 },
            onOpenLinkInPrivateWindow: { privateWindowURL = $0 },
            onCopyLinkAddress: { copiedLink = $0 },
            onSaveImageAs: { savedImage = $0 }
        )

        let request = PrismPageContextMenuRequest(
            pointInView: CGPoint(x: 120, y: 80),
            pageURL: "https://example.com",
            linkURL: "https://example.com/article",
            mediaSourceURL: "https://example.com/hero.png"
        )

        #expect(BravePageContextMenuController.classifyContext(for: request) == .link)

        let menu = controller.buildMenu(for: request, actions: actions, language: .zhHant)
        let openTab = try #require(item(withID: .openLinkInNewTab, in: menu))
        let openWin = try #require(item(withID: .openLinkInNewWindow, in: menu))
        let openPriv = try #require(item(withID: .openLinkInPrivateWindow, in: menu))
        let copyAddr = try #require(item(withID: .copyLinkAddress, in: menu))
        let saveImg = try #require(item(withID: .saveImageAs, in: menu))
        let inspect = try #require(item(withID: .inspectElement, in: menu))

        #expect(openTab.title == "在新分頁開啟連結")
        #expect(openWin.title == "在新視窗開啟")
        #expect(openPriv.title == "在無痕視窗開啟")
        #expect(copyAddr.title == "複製連結網址")
        #expect(saveImg.title == "另存圖片…")
        // Page-level Back/Forward should not clutter a Link context menu.
        #expect(item(withID: .back, in: menu) == nil)

        #expect(controller.triggerItem(openTab) == true)
        #expect(controller.triggerItem(openWin) == true)
        #expect(controller.triggerItem(openPriv) == true)
        #expect(controller.triggerItem(copyAddr) == true)
        #expect(controller.triggerItem(saveImg) == true)
        #expect(controller.triggerItem(inspect) == true)

        #expect(newTabURL == "https://example.com/article")
        #expect(newWindowURL == "https://example.com/article")
        #expect(privateWindowURL == "https://example.com/article")
        #expect(copiedLink == "https://example.com/article")
        #expect(savedImage == "https://example.com/hero.png")
        #expect(inspectedPoint == CGPoint(x: 120, y: 80))
    }

    // MARK: - 3. Image Context Adaptation

    @Test("Image context adapts menu to Open Image in New Tab / Save Image As / Copy Image Address")
    func imageContextMenuAdaptation() throws {
        let controller = BravePageContextMenuController(
            languageProvider: { .zhHant },
            extensionIconPathResolver: { _, _ in nil }
        )

        var openedImageURL: String?
        var savedImageURL: String?
        var copiedImageURL: String?

        let actions = PrismPageContextMenuActions(
            onOpenImageInNewTab: { openedImageURL = $0 },
            onSaveImageAs: { savedImageURL = $0 },
            onCopyImageAddress: { copiedImageURL = $0 }
        )

        let request = PrismPageContextMenuRequest(
            pointInView: CGPoint(x: 240, y: 180),
            pageURL: "https://example.com/gallery",
            mediaSourceURL: "https://cdn.example.com/photo.webp"
        )

        #expect(BravePageContextMenuController.classifyContext(for: request) == .image)

        let menu = controller.buildMenu(for: request, actions: actions, language: .zhHant)
        let openImg = try #require(item(withID: .openImageInNewTab, in: menu))
        let saveImg = try #require(item(withID: .saveImageAs, in: menu))
        let copyImg = try #require(item(withID: .copyImageAddress, in: menu))

        #expect(openImg.title == "在新分頁開啟圖片")
        #expect(saveImg.title == "另存圖片…")
        #expect(copyImg.title == "複製圖片網址")
        #expect(item(withID: .openLinkInNewTab, in: menu) == nil)

        #expect(controller.triggerItem(openImg) == true)
        #expect(controller.triggerItem(saveImg) == true)
        #expect(controller.triggerItem(copyImg) == true)

        #expect(openedImageURL == "https://cdn.example.com/photo.webp")
        #expect(savedImageURL == "https://cdn.example.com/photo.webp")
        #expect(copiedImageURL == "https://cdn.example.com/photo.webp")
    }

    // MARK: - 4. Text Selection Context Adaptation

    @Test("Selection context adapts menu to Copy / Search <Engine> for truncated snippet / Ask Ora AI while passing full text")
    func selectionContextMenuAdaptation() throws {
        let controller = BravePageContextMenuController(
            languageProvider: { .zhHant },
            searchEngineNameProvider: { "DuckDuckGo" },
            extensionIconPathResolver: { _, _ in nil }
        )

        var copiedText: String?
        var searchedText: String?
        var askedOraText: String?

        let actions = PrismPageContextMenuActions(
            onCopySelection: { copiedText = $0 },
            onSearchSelection: { searchedText = $0 },
            onAskOraAI: { askedOraText = $0 }
        )

        let longSelection = "Swift 6 strict concurrency guarantees data-race safety at compile time across MainActor boundaries"
        let request = PrismPageContextMenuRequest(
            pointInView: CGPoint(x: 310, y: 195),
            pageURL: "https://swift.org",
            selectionText: longSelection
        )

        #expect(BravePageContextMenuController.classifyContext(for: request) == .selection)

        let menu = controller.buildMenu(for: request, actions: actions, language: .zhHant)
        let copyItem = try #require(item(withID: .copySelection, in: menu))
        let searchItem = try #require(item(withID: .searchSelection, in: menu))
        let oraItem = try #require(item(withID: .askOraAI, in: menu))

        #expect(copyItem.title == "複製")
        #expect(searchItem.title.hasPrefix("以 DuckDuckGo 搜尋「"))
        #expect(searchItem.title.contains("…」"))
        #expect(oraItem.title == "詢問 Ora AI")

        #expect(controller.triggerItem(copyItem) == true)
        #expect(controller.triggerItem(searchItem) == true)
        #expect(controller.triggerItem(oraItem) == true)

        #expect(copiedText == longSelection)
        #expect(searchedText == longSelection)
        #expect(askedOraText == longSelection)
    }

    // MARK: - 5. Editable Input Context Adaptation

    @Test("Editable input context presents Undo / Redo / Cut / Copy / Paste / Select All and routes all actions")
    func editableInputContextMenuAdaptation() throws {
        let controller = BravePageContextMenuController(
            languageProvider: { .zhHant },
            searchEngineNameProvider: { "Google" },
            extensionIconPathResolver: { _, _ in nil }
        )

        var invoked: [String] = []
        let actions = PrismPageContextMenuActions(
            onSearchSelection: { invoked.append("search:\($0)") },
            onAskOraAI: { invoked.append("ora:\($0)") },
            onUndo: { invoked.append("undo") },
            onRedo: { invoked.append("redo") },
            onCut: { invoked.append("cut") },
            onCopy: { invoked.append("copy") },
            onPaste: { invoked.append("paste") },
            onSelectAll: { invoked.append("selectAll") }
        )

        let request = PrismPageContextMenuRequest(
            pointInView: CGPoint(x: 150, y: 220),
            pageURL: "https://vault.example.com/login",
            selectionText: "hello@example.com",
            isEditable: true
        )

        #expect(BravePageContextMenuController.classifyContext(for: request) == .editable)

        let menu = controller.buildMenu(for: request, actions: actions, language: .zhHant)
        let expectedIDs: [(PrismPageContextMenuItemIdentifier, String)] = [
            (.undo, "復原"),
            (.redo, "重做"),
            (.cut, "剪下"),
            (.copy, "複製"),
            (.paste, "貼上"),
            (.selectAll, "全選"),
        ]
        for (id, expectedTitle) in expectedIDs {
            let menuItem = try #require(item(withID: id, in: menu))
            #expect(menuItem.title == expectedTitle)
            #expect(controller.triggerItem(menuItem) == true)
        }

        // Also verifies selected text inside an editable field exposes Search + Ask Ora AI.
        let searchItem = try #require(item(withID: .searchSelection, in: menu))
        let oraItem = try #require(item(withID: .askOraAI, in: menu))
        #expect(controller.triggerItem(searchItem) == true)
        #expect(controller.triggerItem(oraItem) == true)

        #expect(invoked == [
            "undo", "redo", "cut", "copy", "paste", "selectAll",
            "search:hello@example.com",
            "ora:hello@example.com",
        ])
    }

    // MARK: - 6. Dynamic Chrome Extension Submenu Injection, 16×16 PNG Icon & CommandID Routing

    @Test("Injects Bitwarden-style nested Chrome extension submenu with real 16×16 PNG icon and routes leaf commandID")
    func extensionSubmenuIconAndCommandIDRouting() throws {
        let iconURL = try createTemporaryPNGFile(width: 48, height: 48)
        defer { try? FileManager.default.removeItem(at: iconURL.deletingLastPathComponent()) }

        let controller = BravePageContextMenuController(
            languageProvider: { .zhHant },
            extensionIconPathResolver: { _, _ in nil }
        )

        var executedCommandIDs: [Int32] = []
        let actions = PrismPageContextMenuActions(
            onExecuteExtensionCommand: { executedCommandIDs.append($0) }
        )

        let bitwardenItem = PrismExtensionContextMenuItem(
            commandID: 49000,
            title: "Bitwarden 密碼管理器",
            extensionID: "nngceckbapebfimnlniiiahkandclblb",
            iconPath: iconURL.path,
            children: [
                PrismExtensionContextMenuItem(
                    commandID: 49001,
                    title: "自動填入登入資訊"
                ),
                PrismExtensionContextMenuItem(
                    commandID: 0,
                    title: "",
                    isSeparator: true
                ),
                PrismExtensionContextMenuItem(
                    commandID: 49002,
                    title: "產生密碼（已複製）"
                ),
                PrismExtensionContextMenuItem(
                    commandID: 49003,
                    title: "鎖定保管庫（暫時停用）",
                    isEnabled: false
                ),
            ]
        )

        let request = PrismPageContextMenuRequest(
            pointInView: CGPoint(x: 320, y: 400),
            pageURL: "https://github.com/login",
            pageTitle: "Sign in to GitHub",
            extensionItems: [bitwardenItem]
        )

        let menu = controller.buildMenu(for: request, actions: actions, language: .zhHant)

        // Extension root item appears directly after "Translate to …" (matching Brave Figure 1).
        let translateIndex = try #require(menu.items.firstIndex {
            $0.identifier == PrismPageContextMenuItemIdentifier.translatePage.itemIdentifier
        })
        let extRootItem = try #require(menu.items.dropFirst(translateIndex + 1).first)
        #expect(extRootItem.title == "Bitwarden 密碼管理器")
        #expect(extRootItem.tag == 49000)

        let icon = try #require(extRootItem.image)
        #expect(icon.size == NSSize(width: 16, height: 16))

        let submenu = try #require(extRootItem.submenu)
        #expect(submenu.items.count == 4)
        #expect(submenu.items[0].title == "自動填入登入資訊")
        #expect(submenu.items[1].isSeparatorItem == true)
        #expect(submenu.items[2].title == "產生密碼（已複製）")
        #expect(submenu.items[3].isEnabled == false)

        #expect(controller.triggerItem(submenu.items[0]) == true)
        #expect(controller.triggerItem(submenu.items[2]) == true)
        #expect(controller.triggerItem(submenu.items[3]) == false)

        #expect(executedCommandIDs == [49001, 49002])

        // Also validate CEF JSON bridge decoding (snake_case keys).
        let bridgeJSON = """
        [
          {
            "command_id": 50100,
            "label": "Bitwarden",
            "extension_id": "nngceckbapebfimnlniiiahkandclblb",
            "submenu": [
              { "command_id": 50101, "label": "Autofill", "enabled": true },
              { "is_separator": true },
              { "command_id": 50102, "label": "Copy Username", "enabled": true }
            ]
          }
        ]
        """
        let decoded = PrismExtensionContextMenuItem.decodeJSON(bridgeJSON)
        #expect(decoded.count == 1)
        #expect(decoded[0].commandID == 50100)
        #expect(decoded[0].title == "Bitwarden")
        #expect(decoded[0].children.count == 3)
        #expect(decoded[0].children[0].commandID == 50101)
        #expect(decoded[0].children[1].isSeparator == true)
        #expect(decoded[0].children[2].commandID == 50102)
    }

    // MARK: - 7. CoreImage Crisp QR Code Generation (200×200 NSImage & Genuine PNG Bytes)

    @Test("PageQRCodeGenerator produces crisp 200×200 NSImage and valid PNG bytes, rejecting empty input")
    func qrCodeGenerationImageSizeAndPNGBytes() throws {
        #expect(PageQRCodeGenerator.generateImage(for: "") == nil)
        #expect(PageQRCodeGenerator.generateImage(for: "   \n  ") == nil)
        #expect(PageQRCodeGenerator.generatePNGData(for: "") == nil)

        let url = "https://www.brave.com/prism-test?lang=zh-TW&ref=context-menu"
        let image = try #require(PageQRCodeGenerator.generateImage(for: url))
        #expect(image.isValid == true)
        #expect(image.size == NSSize(width: 200, height: 200))

        let cgImage = try #require(image.cgImage(forProposedRect: nil, context: nil, hints: nil))
        #expect(cgImage.width == 200)
        #expect(cgImage.height == 200)

        let pngData = try #require(PageQRCodeGenerator.generatePNGData(for: url))
        #expect(pngData.count > 200)
        // Verify genuine PNG signature (89 50 4E 47 0D 0A 1A 0A).
        let pngSignature: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
        #expect(Array(pngData.prefix(8)) == pngSignature)

        let suggested = PageQRCodeGenerator.suggestedFilename(for: "Prism / Test: Page", urlString: url)
        #expect(suggested.hasPrefix("qrcode-"))
        #expect(suggested.hasSuffix(".png"))
        #expect(suggested.contains("/") == false)
    }

    // MARK: - 8. PageQRCodePopoverController Lifecycle, Panel Invariants, Copy, Real PNG Save & Dismissal

    @Test("PageQRCodePopoverController uses arrowless borderless child NSPanel with isReleasedWhenClosed == false, real PNG export, Copy URL, Esc & outside-click dismissal")
    func qrCodePopoverLifecycleAndRealDiskExport() throws {
        _ = NSApplication.shared

        let parentWindow = NSWindow(
            contentRect: NSRect(x: 100, y: 100, width: 1024, height: 720),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        parentWindow.isReleasedWhenClosed = false
        parentWindow.appearance = NSAppearance(named: .darkAqua)
        let anchorView = NSView(frame: NSRect(x: 200, y: 300, width: 400, height: 240))
        parentWindow.contentView?.addSubview(anchorView)

        let controller = PageQRCodePopoverController()
        defer {
            controller.close()
            parentWindow.orderOut(nil)
            parentWindow.contentView = nil
            parentWindow.close()
        }

        var willPresentCount = 0
        var didCloseCount = 0
        var copiedURLs: [String] = []
        var savedURLs: [URL] = []

        controller.onWillPresent = { willPresentCount += 1 }
        controller.onDidClose = { didCloseCount += 1 }
        controller.onDidCopyURL = { copiedURLs.append($0) }
        controller.onDidSavePNG = { savedURLs.append($0) }
        controller.pasteboardWriter = { _ in true }

        let targetURL = "https://projectprism.dev/docs/devtools"
        controller.present(
            forURL: targetURL,
            pageTitle: "Prism DevTools",
            relativeTo: anchorView,
            at: NSPoint(x: 180, y: 120),
            language: .zhHant
        )

        #expect(controller.isShown == true)
        #expect(willPresentCount == 1)
        #expect(controller.currentURLString == targetURL)
        #expect(controller.qrImage?.size == NSSize(width: 200, height: 200))

        let panel = try #require(controller.panel)
        #expect(panel.isReleasedWhenClosed == false)
        #expect(panel.styleMask.contains(.borderless) == true)
        #expect(panel.styleMask.contains(.nonactivatingPanel) == true)
        #expect(panel.parent === parentWindow)
        #expect(panel.appearance?.name == .darkAqua)

        // Copy URL succeeds cleanly.
        #expect(controller.copyCurrentURL() == true)
        #expect(controller.didCopyURLRecently == true)
        #expect(copiedURLs == [targetURL])

        // Cancelled NSSavePanel returns nil with zero fake success.
        controller.savePanelDestinationProvider = { _, _ in nil }
        #expect(controller.downloadPNG() == nil)
        #expect(controller.lastSavedFileURL == nil)
        #expect(controller.lastErrorMessage == nil)
        #expect(savedURLs.isEmpty)

        // Real disk write saves valid PNG bytes to temporary directory.
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("prism-qr-save-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let exportURL = tempDir.appendingPathComponent("exported-qr.png")
        controller.savePanelDestinationProvider = { _, _ in exportURL }
        let saved = try #require(controller.downloadPNG())
        #expect(saved == exportURL)
        #expect(controller.lastSavedFileURL == exportURL)
        #expect(controller.lastErrorMessage == nil)
        #expect(savedURLs == [exportURL])

        let writtenBytes = try Data(contentsOf: exportURL)
        #expect(Array(writtenBytes.prefix(8)) == [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])

        // Unwritable path reports real error and never fakes success.
        let invalidDestination = tempDir.appendingPathComponent("nonexistent-dir/nested/qr.png")
        controller.savePanelDestinationProvider = { _, _ in invalidDestination }
        #expect(controller.downloadPNG() == nil)
        #expect(controller.lastSavedFileURL == nil)
        #expect(controller.lastErrorMessage != nil)

        // Inside-panel click does NOT dismiss; outside click DOES dismiss.
        let insidePoint = NSPoint(x: panel.frame.midX, y: panel.frame.midY)
        #expect(controller.handleMouseDownAtScreenPoint(insidePoint) == false)
        #expect(controller.isShown == true)

        let outsidePoint = NSPoint(x: panel.frame.minX - 40, y: panel.frame.minY - 40)
        #expect(controller.handleMouseDownAtScreenPoint(outsidePoint) == true)
        #expect(controller.isShown == false)
        #expect(controller.panel == nil)
        #expect(didCloseCount == 1)

        // Re-present in light theme and verify Esc dismissal + appearance sync.
        parentWindow.appearance = NSAppearance(named: .aqua)
        controller.present(forURL: targetURL, pageTitle: "Light Test", in: parentWindow, language: .english)
        #expect(controller.isShown == true)
        #expect(controller.panel?.appearance?.name == .aqua)
        #expect(controller.panel?.isReleasedWhenClosed == false)
        #expect(controller.handleEscapeKeyEvent() == true)
        #expect(controller.isShown == false)
        #expect(didCloseCount == 2)
    }

    // MARK: - 9. Extension Record Absolute/Relative Icon Resolution & System NotificationCenter Alignment

    @Test("resolveExtensionIconPath accepts in-sandbox absolute & relative icon paths while blocking outside-installPath traversal")
    func extensionRecordAbsoluteIconPathResolutionAndSandboxGuard() throws {
        let rootDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("prism-ext-icon-resolve-\(UUID().uuidString)", isDirectory: true)
        let extDir = rootDir.appendingPathComponent("bitwarden-ext", isDirectory: true)
        let iconsDir = extDir.appendingPathComponent("icons", isDirectory: true)
        let outsideDir = rootDir.appendingPathComponent("outside", isDirectory: true)
        try FileManager.default.createDirectory(at: iconsDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outsideDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: rootDir) }

        let tempIcon = try createTemporaryPNGFile(width: 32, height: 32)
        defer { try? FileManager.default.removeItem(at: tempIcon.deletingLastPathComponent()) }

        let insideIconURL = iconsDir.appendingPathComponent("icon48.png")
        let outsideIconURL = outsideDir.appendingPathComponent("secret.png")
        try FileManager.default.copyItem(at: tempIcon, to: insideIconURL)
        try FileManager.default.copyItem(at: tempIcon, to: outsideIconURL)

        let resolvedExpectedPath = insideIconURL.standardizedFileURL.resolvingSymlinksInPath().path

        // 1. Absolute iconPath inside installPath (real ChromeExtensionManager storage format).
        let absoluteRecord = ChromeExtensionRecord(
            id: "nngceckbapebfimnlniiiahkandclblb",
            name: "Bitwarden",
            version: "1.0.0",
            description: "Password Manager",
            iconPath: insideIconURL.path,
            installPath: extDir.path,
            manifestVersion: 3
        )
        let resolvedAbsolute = try #require(BravePageContextMenuController.resolveExtensionIconPath(for: absoluteRecord))
        #expect(resolvedAbsolute == resolvedExpectedPath)
        let loadedIcon = try #require(BravePageContextMenuController.loadExtensionIcon(atPath: resolvedAbsolute))
        #expect(loadedIcon.size == NSSize(width: 16, height: 16))

        // 2. Relative iconPath inside installPath (and leading-slash web-root path).
        let relativeRecord = ChromeExtensionRecord(
            id: "nngceckbapebfimnlniiiahkandclblb",
            name: "Bitwarden",
            version: "1.0.0",
            description: "Password Manager",
            iconPath: "icons/icon48.png",
            installPath: extDir.path,
            manifestVersion: 3
        )
        #expect(BravePageContextMenuController.resolveExtensionIconPath(for: relativeRecord) == resolvedExpectedPath)

        let webRootRecord = ChromeExtensionRecord(
            id: "nngceckbapebfimnlniiiahkandclblb",
            name: "Bitwarden",
            version: "1.0.0",
            description: "Password Manager",
            iconPath: "/icons/icon48.png",
            installPath: extDir.path,
            manifestVersion: 3
        )
        #expect(BravePageContextMenuController.resolveExtensionIconPath(for: webRootRecord) == resolvedExpectedPath)

        // 3. Absolute iconPath outside installPath MUST be rejected.
        let outsideRecord = ChromeExtensionRecord(
            id: "malicious-ext",
            name: "Outside",
            version: "1.0.0",
            description: "",
            iconPath: outsideIconURL.path,
            installPath: extDir.path,
            manifestVersion: 3
        )
        #expect(BravePageContextMenuController.resolveExtensionIconPath(for: outsideRecord) == nil)
    }

    @Test("PageQRCodePopoverController registers NSWindow/NSApplication lifecycle observers on NotificationCenter.default even with a custom notificationCenter")
    func qrCodePopoverTracksDefaultCenterSystemNotifications() {
        _ = NSApplication.shared

        let customCenter = NotificationCenter()
        let parentWindow = NSWindow(
            contentRect: NSRect(x: 120, y: 120, width: 900, height: 640),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        parentWindow.isReleasedWhenClosed = false

        final class NotificationCounter: @unchecked Sendable {
            private let lock = NSLock()
            private var presentCount = 0
            private var closeCount = 0

            func recordPresent() {
                lock.lock()
                presentCount += 1
                lock.unlock()
            }

            func recordClose() {
                lock.lock()
                closeCount += 1
                lock.unlock()
            }

            var values: (present: Int, close: Int) {
                lock.lock()
                defer { lock.unlock() }
                return (presentCount, closeCount)
            }
        }

        let counter = NotificationCounter()
        let presentToken = customCenter.addObserver(
            forName: .prismPopoverWillPresentTextInput,
            object: parentWindow,
            queue: nil
        ) { _ in
            counter.recordPresent()
        }
        let closeToken = customCenter.addObserver(
            forName: .prismPopoverDidCloseTextInput,
            object: parentWindow,
            queue: nil
        ) { _ in
            counter.recordClose()
        }
        defer {
            customCenter.removeObserver(presentToken)
            customCenter.removeObserver(closeToken)
        }

        let controller = PageQRCodePopoverController(notificationCenter: customCenter)
        defer {
            controller.close()
            parentWindow.orderOut(nil)
            parentWindow.contentView = nil
            parentWindow.close()
        }

        controller.present(forURL: "https://example.com/qr", pageTitle: "QR", in: parentWindow, language: .english)
        #expect(controller.isShown == true)
        #expect(counter.values.present == 1)

        // System NSWindow.willCloseNotification arrives on NotificationCenter.default and closes the panel.
        NotificationCenter.default.post(name: NSWindow.willCloseNotification, object: parentWindow)
        #expect(controller.isShown == false)
        #expect(counter.values.close == 1)
    }
}
