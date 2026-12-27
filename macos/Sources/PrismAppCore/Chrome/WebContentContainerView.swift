import AppKit

/// Hosts per-tab native CEF `NSView` instances with zero-recreation tab switching,
/// two-finger trackpad back/forward swipe support, instant `Esc` agent takeover,
/// and a clean Sprint 3 extension slot for the future 44px Side Panel Rail.
@MainActor
public final class WebContentContainerView: NSView {
    public var onSwipeBack: (() -> Void)?
    public var onSwipeForward: (() -> Void)?
    public var onEmergencyCancelAgent: (() -> Void)?

    private let primaryHostArea = NSView()
    private var hostedViewsByTabID: [UUID: NSView] = [:]
    private var activeTabID: UUID?
    private var sidePanelSlot: SidePanelSlotProviding?
    private var primaryTrailingConstraint: NSLayoutConstraint?

    public var hostedTabCount: Int {
        hostedViewsByTabID.count
    }

    public override var acceptsFirstResponder: Bool {
        true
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
        primaryHostArea.translatesAutoresizingMaskIntoConstraints = false
        addSubview(primaryHostArea)

        let trailing = primaryHostArea.trailingAnchor.constraint(equalTo: trailingAnchor)
        primaryTrailingConstraint = trailing

        NSLayoutConstraint.activate([
            primaryHostArea.leadingAnchor.constraint(equalTo: leadingAnchor),
            primaryHostArea.topAnchor.constraint(equalTo: topAnchor),
            primaryHostArea.bottomAnchor.constraint(equalTo: bottomAnchor),
            trailing,
        ])
    }

    /// Mounts a tab's dedicated native CEF `NSView` into this window's isolated container.
    public func mountView(_ view: NSView, forTabID tabID: UUID, makeActive: Bool) {
        if let previous = hostedViewsByTabID[tabID], previous !== view {
            previous.removeFromSuperview()
        }

        view.translatesAutoresizingMaskIntoConstraints = false
        if view.superview !== primaryHostArea {
            primaryHostArea.addSubview(view)
            NSLayoutConstraint.activate([
                view.leadingAnchor.constraint(equalTo: primaryHostArea.leadingAnchor),
                view.trailingAnchor.constraint(equalTo: primaryHostArea.trailingAnchor),
                view.topAnchor.constraint(equalTo: primaryHostArea.topAnchor),
                view.bottomAnchor.constraint(equalTo: primaryHostArea.bottomAnchor),
            ])
        }

        hostedViewsByTabID[tabID] = view
        if makeActive {
            showTab(tabID)
        } else {
            view.isHidden = true
        }
    }

    /// Switches visible tab view without destroying sibling WebContents views.
    public func showTab(_ tabID: UUID) {
        if let currentID = activeTabID, currentID != tabID {
            hostedViewsByTabID[currentID]?.isHidden = true
        }
        activeTabID = tabID
        hostedViewsByTabID[tabID]?.isHidden = false
    }

    /// Removes and detaches a closed tab's `NSView` from this window.
    public func unmountTab(_ tabID: UUID) {
        if let view = hostedViewsByTabID.removeValue(forKey: tabID) {
            view.removeFromSuperview()
        }
        if activeTabID == tabID {
            activeTabID = nil
        }
    }

    /// Reserves a clean Sprint 3 slot for attaching the future 44px Native Side Panel Rail.
    public func attachSidePanelSlot(_ provider: SidePanelSlotProviding?) {
        sidePanelSlot?.containerView.removeFromSuperview()
        sidePanelSlot = provider

        guard let provider else {
            primaryTrailingConstraint?.isActive = false
            let trailing = primaryHostArea.trailingAnchor.constraint(equalTo: trailingAnchor)
            primaryTrailingConstraint = trailing
            trailing.isActive = true
            return
        }

        let panelView = provider.containerView
        panelView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(panelView)

        primaryTrailingConstraint?.isActive = false
        let trailing = primaryHostArea.trailingAnchor.constraint(equalTo: panelView.leadingAnchor)
        primaryTrailingConstraint = trailing

        NSLayoutConstraint.activate([
            trailing,
            panelView.topAnchor.constraint(equalTo: topAnchor),
            panelView.bottomAnchor.constraint(equalTo: bottomAnchor),
            panelView.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
    }

    // MARK: - Native Trackpad Swipe & Esc Hardware Takeover

    public override func swipe(with event: NSEvent) {
        handleSwipe(deltaX: event.deltaX)
    }

    /// Directly testable trackpad horizontal swipe dispatcher.
    public func handleSwipe(deltaX: CGFloat) {
        if deltaX > 0 {
            onSwipeBack?()
        } else if deltaX < 0 {
            onSwipeForward?()
        }
    }

    public override func cancelOperation(_ sender: Any?) {
        onEmergencyCancelAgent?()
    }

    public override func keyDown(with event: NSEvent) {
        // Hardware Esc key (kVK_Escape == 53) must immediately trigger 100ms agent takeover.
        if event.keyCode == 53 {
            onEmergencyCancelAgent?()
            return
        }
        super.keyDown(with: event)
    }
}
