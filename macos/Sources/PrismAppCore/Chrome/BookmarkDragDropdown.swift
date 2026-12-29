import AppKit

// MARK: - Bookmark Drag Payload

internal struct BookmarkDragPayload: Codable, Sendable, Equatable {
    enum Kind: String, Codable, Sendable {
        case bookmark
        case folder
    }

    let kind: Kind
    let url: String?
    let folderPath: [String]

    init(kind: Kind, url: String?, folderPath: [String]) {
        self.kind = kind
        self.url = url
        self.folderPath = folderPath
    }

    @MainActor
    static func decode(from pasteboard: NSPasteboard) -> BookmarkDragPayload? {
        if let rawData = pasteboard.data(forType: BookmarksBarView.bookmarkDragPasteboardType),
           let decoded = try? JSONDecoder().decode(BookmarkDragPayload.self, from: rawData)
        {
            return decoded
        }
        return nil
    }

    @MainActor
    func makeDraggingItem(from sourceView: NSView) -> NSDraggingItem {
        let pbItem = NSPasteboardItem()
        if let data = try? JSONEncoder().encode(self) {
            pbItem.setData(data, forType: BookmarksBarView.bookmarkDragPasteboardType)
        }
        if let url, !url.isEmpty {
            pbItem.setString(url, forType: .URL)
            pbItem.setString(url, forType: .string)
        }
        let draggingItem = NSDraggingItem(pasteboardWriter: pbItem)
        let snapshotBounds = sourceView.bounds
        let image: NSImage
        if snapshotBounds.width > 1, snapshotBounds.height > 1,
           let rep = sourceView.bitmapImageRepForCachingDisplay(in: snapshotBounds)
        {
            sourceView.cacheDisplay(in: snapshotBounds, to: rep)
            let img = NSImage(size: snapshotBounds.size)
            img.addRepresentation(rep)
            image = img
        } else {
            image = BookmarksBarView.makeFolderSymbolImage()
        }
        draggingItem.setDraggingFrame(snapshotBounds, contents: image)
        return draggingItem
    }
}

// MARK: - Draggable Floating Dropdown Panel Controller

@MainActor
internal final class BookmarkDraggableDropdownController: NSObject {
    private static let rowHeight: CGFloat = 28
    private static let panelWidth: CGFloat = 276
    private static let verticalPadding: CGFloat = 6
    private static let maxVisibleRows: Int = 18

    private let nodes: [BookmarkBarNode]
    private let folderPath: [String]
    private let faviconCache: FaviconCache
    private let emptyLabel: String
    private let onSelectBookmark: (ImportedBookmark) -> Void
    private let onBookmarkContextMenu: (ImportedBookmark) -> NSMenu
    private let onFolderContextMenu: (BookmarkBarFolder) -> NSMenu
    private let onPerformDrop: (BookmarkDragPayload, [String], String?, [String]?) -> Bool
    private let onClosed: () -> Void

    private var panel: NSPanel?
    private var childController: BookmarkDraggableDropdownController?
    private var localEventMonitor: Any?
    private var globalEventMonitor: Any?
    private var isClosed = false
    private let isChildPanel: Bool

    init(
        nodes: [BookmarkBarNode],
        folderPath: [String],
        faviconCache: FaviconCache,
        emptyLabel: String,
        isChildPanel: Bool = false,
        onSelectBookmark: @escaping (ImportedBookmark) -> Void,
        onBookmarkContextMenu: @escaping (ImportedBookmark) -> NSMenu,
        onFolderContextMenu: @escaping (BookmarkBarFolder) -> NSMenu,
        onPerformDrop: @escaping (BookmarkDragPayload, [String], String?, [String]?) -> Bool,
        onClosed: @escaping () -> Void
    ) {
        self.nodes = nodes
        self.folderPath = folderPath
        self.faviconCache = faviconCache
        self.emptyLabel = emptyLabel
        self.isChildPanel = isChildPanel
        self.onSelectBookmark = onSelectBookmark
        self.onBookmarkContextMenu = onBookmarkContextMenu
        self.onFolderContextMenu = onFolderContextMenu
        self.onPerformDrop = onPerformDrop
        self.onClosed = onClosed
        super.init()
    }

    func show(relativeTo anchorView: NSView, openToSide: Bool = false) {
        guard let anchorWindow = anchorView.window else { return }
        let anchorInWindow = anchorView.convert(anchorView.bounds, to: nil)
        let anchorOnScreen = anchorWindow.convertToScreen(anchorInWindow)

        let rowCount = max(1, nodes.count)
        let visibleRows = min(rowCount, Self.maxVisibleRows)
        let contentHeight = CGFloat(visibleRows) * Self.rowHeight + Self.verticalPadding * 2
        let panelSize = NSSize(width: Self.panelWidth, height: contentHeight)

        let screenFrame = anchorWindow.screen?.visibleFrame ?? NSScreen.main?.visibleFrame
            ?? NSRect(x: 0, y: 0, width: 1440, height: 900)

        var originX: CGFloat
        var originY: CGFloat
        if openToSide {
            originX = anchorOnScreen.maxX - 2
            if originX + panelSize.width > screenFrame.maxX - 8 {
                originX = max(screenFrame.minX + 8, anchorOnScreen.minX - panelSize.width + 2)
            }
            originY = anchorOnScreen.maxY - panelSize.height + Self.verticalPadding
        } else {
            originX = anchorOnScreen.minX
            if originX + panelSize.width > screenFrame.maxX - 8 {
                originX = max(screenFrame.minX + 8, screenFrame.maxX - panelSize.width - 8)
            }
            originY = anchorOnScreen.minY - panelSize.height - 2
        }
        if originY < screenFrame.minY + 8 {
            originY = min(screenFrame.maxY - panelSize.height - 8, screenFrame.minY + 8)
        }

        let panelRect = NSRect(origin: NSPoint(x: originX, y: originY), size: panelSize)
        let floatingPanel = NSPanel(
            contentRect: panelRect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        floatingPanel.level = .popUpMenu
        floatingPanel.isOpaque = false
        floatingPanel.backgroundColor = .clear
        floatingPanel.hasShadow = true
        floatingPanel.hidesOnDeactivate = true
        floatingPanel.collectionBehavior = [.transient, .ignoresCycle, .moveToActiveSpace]

        let effectView = NSVisualEffectView(frame: NSRect(origin: .zero, size: panelSize))
        effectView.material = .popover
        effectView.state = .active
        effectView.blendingMode = .behindWindow
        effectView.wantsLayer = true
        effectView.layer?.cornerRadius = 10
        effectView.layer?.masksToBounds = true
        effectView.layer?.borderWidth = 1
        effectView.layer?.borderColor = NSColor.separatorColor.withAlphaComponent(0.35).cgColor

        let scrollView = NSScrollView(frame: effectView.bounds)
        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = rowCount > Self.maxVisibleRows
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder
        scrollView.autoresizingMask = [.width, .height]

        let docHeight = CGFloat(rowCount) * Self.rowHeight + Self.verticalPadding * 2
        let listContainer = BookmarkDropdownListView(
            frame: NSRect(x: 0, y: 0, width: panelSize.width, height: docHeight),
            nodes: nodes,
            folderPath: folderPath,
            onPerformDrop: { [weak self] payload, destFolder, beforeURL, beforeFolder in
                self?.onPerformDrop(payload, destFolder, beforeURL, beforeFolder) ?? false
            }
        )

        if nodes.isEmpty {
            let emptyField = NSTextField(labelWithString: emptyLabel)
            emptyField.font = .systemFont(ofSize: 12)
            emptyField.textColor = .secondaryLabelColor
            emptyField.frame = NSRect(x: 12, y: Self.verticalPadding + 5, width: panelSize.width - 24, height: 18)
            listContainer.addSubview(emptyField)
        } else {
            for (idx, node) in nodes.enumerated() {
                let rowY = Self.verticalPadding + CGFloat(idx) * Self.rowHeight
                let rowFrame = NSRect(x: 6, y: rowY, width: panelSize.width - 12, height: Self.rowHeight)
                let rowView = BookmarkDropdownRowView(
                    frame: rowFrame,
                    node: node,
                    faviconCache: faviconCache,
                    onClickBookmark: { [weak self] bm in
                        self?.onSelectBookmark(bm)
                    },
                    onHoverFolder: { [weak self] folder, anchor in
                        self?.openChildDropdown(for: folder, anchorView: anchor)
                    },
                    onHoverBookmark: { [weak self] in
                        self?.closeChildDropdown()
                    },
                    onContextMenu: { [weak self] node in
                        guard let self else { return NSMenu() }
                        switch node {
                        case .bookmark(let bm):
                            return self.onBookmarkContextMenu(bm)
                        case .folder(let folder):
                            return self.onFolderContextMenu(folder)
                        }
                    }
                )
                listContainer.addSubview(rowView)
            }
        }

        scrollView.documentView = listContainer
        if let clipView = scrollView.contentView as NSClipView? {
            clipView.scroll(to: NSPoint(x: 0, y: 0))
        }
        effectView.addSubview(scrollView)
        floatingPanel.contentView = effectView

        anchorWindow.addChildWindow(floatingPanel, ordered: .above)
        floatingPanel.orderFront(nil)
        self.panel = floatingPanel

        if !isChildPanel {
            installDismissMonitors()
        }
    }

    func containsScreenPoint(_ point: NSPoint) -> Bool {
        if let frame = panel?.frame, frame.contains(point) {
            return true
        }
        return childController?.containsScreenPoint(point) ?? false
    }

    private func openChildDropdown(for folder: BookmarkBarFolder, anchorView: NSView) {
        closeChildDropdown()
        let child = BookmarkDraggableDropdownController(
            nodes: folder.children,
            folderPath: folder.path,
            faviconCache: faviconCache,
            emptyLabel: emptyLabel,
            isChildPanel: true,
            onSelectBookmark: onSelectBookmark,
            onBookmarkContextMenu: onBookmarkContextMenu,
            onFolderContextMenu: onFolderContextMenu,
            onPerformDrop: onPerformDrop,
            onClosed: {}
        )
        childController = child
        child.show(relativeTo: anchorView, openToSide: true)
    }

    private func closeChildDropdown() {
        childController?.close()
        childController = nil
    }

    private func installDismissMonitors() {
        localEventMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .keyDown]) { [weak self] event in
            guard let self else { return event }
            if event.type == .keyDown && event.keyCode == 53 { // Escape
                self.close()
                return nil
            }
            if event.type == .leftMouseDown || event.type == .rightMouseDown {
                let screenPoint = NSEvent.mouseLocation
                if !self.containsScreenPoint(screenPoint) {
                    self.close()
                }
            }
            return event
        }
        globalEventMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.close()
            }
        }
    }

    func close() {
        guard !isClosed else { return }
        isClosed = true
        closeChildDropdown()
        if let local = localEventMonitor {
            NSEvent.removeMonitor(local)
            localEventMonitor = nil
        }
        if let global = globalEventMonitor {
            NSEvent.removeMonitor(global)
            globalEventMonitor = nil
        }
        if let panel {
            panel.parent?.removeChildWindow(panel)
            panel.orderOut(nil)
            self.panel = nil
        }
        onClosed()
    }
}

// MARK: - Flipped Dropdown List View (Drop Target)

@MainActor
private final class BookmarkDropdownListView: NSView {
    override var isFlipped: Bool { true }

    private let nodes: [BookmarkBarNode]
    private let folderPath: [String]
    private let onPerformDrop: (BookmarkDragPayload, [String], String?, [String]?) -> Bool
    private let dropLine = NSView()

    init(
        frame: NSRect,
        nodes: [BookmarkBarNode],
        folderPath: [String],
        onPerformDrop: @escaping (BookmarkDragPayload, [String], String?, [String]?) -> Bool
    ) {
        self.nodes = nodes
        self.folderPath = folderPath
        self.onPerformDrop = onPerformDrop
        super.init(frame: frame)
        registerForDraggedTypes([BookmarksBarView.bookmarkDragPasteboardType])

        dropLine.wantsLayer = true
        dropLine.layer?.backgroundColor = NSColor.controlAccentColor.cgColor
        dropLine.isHidden = true
        addSubview(dropLine)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    private func insertionIndex(for point: NSPoint) -> Int {
        let rowHeight: CGFloat = 28
        let offsetY = max(0, point.y - 6)
        let idx = Int((offsetY / rowHeight).rounded())
        return max(0, min(nodes.count, idx))
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        draggingUpdated(sender)
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard BookmarkDragPayload.decode(from: sender.draggingPasteboard) != nil else {
            dropLine.isHidden = true
            return []
        }
        let point = convert(sender.draggingLocation, from: nil)
        let idx = insertionIndex(for: point)
        let lineY = 6 + CGFloat(idx) * 28 - 1
        dropLine.frame = NSRect(x: 8, y: lineY, width: bounds.width - 16, height: 2)
        dropLine.isHidden = false
        addSubview(dropLine, positioned: .above, relativeTo: nil)
        return .move
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        dropLine.isHidden = true
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        defer { dropLine.isHidden = true }
        guard let payload = BookmarkDragPayload.decode(from: sender.draggingPasteboard) else {
            return false
        }
        let point = convert(sender.draggingLocation, from: nil)
        let idx = insertionIndex(for: point)
        var beforeURL: String?
        var beforeFolder: [String]?
        if idx < nodes.count {
            switch nodes[idx] {
            case .bookmark(let bm): beforeURL = bm.url
            case .folder(let f): beforeFolder = f.path
            }
        }
        return onPerformDrop(payload, folderPath, beforeURL, beforeFolder)
    }
}

// MARK: - Draggable Dropdown Row View

@MainActor
private final class BookmarkDropdownRowView: NSView, NSDraggingSource {
    private let node: BookmarkBarNode
    private let onClickBookmark: (ImportedBookmark) -> Void
    private let onHoverFolder: (BookmarkBarFolder, NSView) -> Void
    private let onHoverBookmark: () -> Void
    private let onContextMenu: (BookmarkBarNode) -> NSMenu

    private let iconView = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let chevronView = NSImageView()
    private var trackingArea: NSTrackingArea?
    private var isHovered = false

    init(
        frame: NSRect,
        node: BookmarkBarNode,
        faviconCache: FaviconCache,
        onClickBookmark: @escaping (ImportedBookmark) -> Void,
        onHoverFolder: @escaping (BookmarkBarFolder, NSView) -> Void,
        onHoverBookmark: @escaping () -> Void,
        onContextMenu: @escaping (BookmarkBarNode) -> NSMenu
    ) {
        self.node = node
        self.onClickBookmark = onClickBookmark
        self.onHoverFolder = onHoverFolder
        self.onHoverBookmark = onHoverBookmark
        self.onContextMenu = onContextMenu
        super.init(frame: frame)

        wantsLayer = true
        layer?.cornerRadius = 6

        iconView.frame = NSRect(x: 8, y: 6, width: 16, height: 16)
        iconView.imageScaling = .scaleProportionallyDown
        addSubview(iconView)

        titleLabel.font = .systemFont(ofSize: 12.5, weight: .regular)
        titleLabel.textColor = .labelColor
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.maximumNumberOfLines = 1
        addSubview(titleLabel)

        switch node {
        case .bookmark(let bookmark):
            let trimmed = bookmark.title.trimmingCharacters(in: .whitespacesAndNewlines)
            let display = trimmed.isEmpty ? AddressBarInputResolver.displayTitle(for: bookmark.url) : trimmed
            titleLabel.stringValue = display
            titleLabel.frame = NSRect(x: 30, y: 5, width: frame.width - 38, height: 18)
            toolTip = "\(display)\n\(bookmark.url)"

            if let cached = faviconCache.cachedFavicon(forPageURL: bookmark.url, explicitIconURL: bookmark.faviconURL) {
                let copy = (cached.copy() as? NSImage) ?? cached
                copy.size = NSSize(width: 16, height: 16)
                copy.isTemplate = false
                iconView.image = copy
            } else {
                iconView.image = BookmarksBarView.makeDefaultBookmarkIcon(for: bookmark.url)
                iconView.contentTintColor = .secondaryLabelColor
                faviconCache.loadFavicon(forPageURL: bookmark.url, explicitIconURL: bookmark.faviconURL) { [weak self] img in
                    guard let self, let img else { return }
                    let copy = (img.copy() as? NSImage) ?? img
                    copy.size = NSSize(width: 16, height: 16)
                    copy.isTemplate = false
                    self.iconView.contentTintColor = nil
                    self.iconView.image = copy
                }
            }

        case .folder(let folder):
            titleLabel.stringValue = folder.name
            titleLabel.frame = NSRect(x: 30, y: 5, width: frame.width - 54, height: 18)
            iconView.image = BookmarksBarView.makeFolderSymbolImage()
            iconView.contentTintColor = .secondaryLabelColor
            toolTip = folder.name

            chevronView.frame = NSRect(x: frame.width - 20, y: 8, width: 12, height: 12)
            chevronView.image = NSImage(systemSymbolName: "chevron.right", accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 10, weight: .semibold))
            chevronView.contentTintColor = .tertiaryLabelColor
            addSubview(chevronView)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingArea {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        updateHighlight()
        switch node {
        case .folder(let folder):
            onHoverFolder(folder, self)
        case .bookmark:
            onHoverBookmark()
        }
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        updateHighlight()
    }

    private func updateHighlight() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            self.layer?.backgroundColor = self.isHovered
                ? NSColor.controlAccentColor.withAlphaComponent(0.18).cgColor
                : NSColor.clear.cgColor
        }
    }

    override func rightMouseDown(with event: NSEvent) {
        let menu = onContextMenu(node)
        NSMenu.popUpContextMenu(menu, with: event, for: self)
    }

    override func mouseDown(with event: NSEvent) {
        if event.modifierFlags.contains(.control) {
            let menu = onContextMenu(node)
            NSMenu.popUpContextMenu(menu, with: event, for: self)
            return
        }
        guard let window else { return }
        let startPoint = event.locationInWindow
        var didStartDrag = false
        while let nextEvent = window.nextEvent(matching: [.leftMouseDragged, .leftMouseUp]) {
            if nextEvent.type == .leftMouseUp {
                break
            }
            let dx = nextEvent.locationInWindow.x - startPoint.x
            let dy = nextEvent.locationInWindow.y - startPoint.y
            if hypot(dx, dy) >= 4.0 {
                didStartDrag = true
                let payload: BookmarkDragPayload
                switch node {
                case .bookmark(let bm):
                    payload = BookmarkDragPayload(kind: .bookmark, url: bm.url, folderPath: bm.folderPath)
                case .folder(let folder):
                    payload = BookmarkDragPayload(kind: .folder, url: nil, folderPath: folder.path)
                }
                let item = payload.makeDraggingItem(from: self)
                beginDraggingSession(with: [item], event: event, source: self)
                break
            }
        }
        if !didStartDrag {
            if case .bookmark(let bm) = node {
                onClickBookmark(bm)
            } else if case .folder(let folder) = node {
                onHoverFolder(folder, self)
            }
        }
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        .move
    }
}
