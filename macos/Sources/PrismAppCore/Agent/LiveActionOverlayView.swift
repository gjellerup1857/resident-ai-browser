import AppKit
import QuartzCore

/// Immutable visual state snapshot rendered by `LiveActionOverlayView`.
public struct LiveActionOverlayState: Sendable, Equatable {
    public let isActive: Bool
    public let stepIndex: Int
    public let totalSteps: Int
    public let actionSummary: String
    public let cursorPoint: CGPoint?
    public let highlightRect: CGRect?
    public let targetLabel: String?
    public let escHintText: String

    public static let inactive = LiveActionOverlayState(
        isActive: false,
        stepIndex: 0,
        totalSteps: 0,
        actionSummary: "",
        cursorPoint: nil,
        highlightRect: nil,
        targetLabel: nil,
        escHintText: "按 Esc 立即接管"
    )

    public init(
        isActive: Bool,
        stepIndex: Int,
        totalSteps: Int,
        actionSummary: String,
        cursorPoint: CGPoint?,
        highlightRect: CGRect?,
        targetLabel: String?,
        escHintText: String = "按 Esc 立即接管"
    ) {
        self.isActive = isActive
        self.stepIndex = stepIndex
        self.totalSteps = totalSteps
        self.actionSummary = actionSummary
        self.cursorPoint = cursorPoint
        self.highlightRect = highlightRect
        self.targetLabel = targetLabel
        self.escHintText = escHintText
    }
}

/// Pure native Swift 6 + AppKit non-intrusive visual overlay rendered above browser content
/// while a Live Action Agent is executing.
///
/// Architectural guarantees:
/// - **Zero input interference**: `hitTest(_:)` unconditionally returns `nil` so all pointer
///   clicks, right-clicks, drags, and trackpad scrolls pass straight through to the underlying view.
/// - **120Hz ProMotion-friendly**: Target highlight pulse and cursor motion run on GPU-composited
///   `CAShapeLayer`s respecting macOS Reduce Motion.
/// - **Instant Esc dismissal**: `dismissImmediately()` clears all layers and hides the overlay
///   synchronously (< 0.1ms) without waiting on animation completion.
@MainActor
public final class LiveActionOverlayView: NSView {
    private static let pulseAnimationKey = "prism.liveAction.highlightPulse"

    public private(set) var state: LiveActionOverlayState = .inactive

    public var isOverlayActive: Bool { state.isActive }
    public var cursorPoint: CGPoint? { state.cursorPoint }
    public var highlightRect: CGRect? { state.highlightRect }
    public var currentStepIndex: Int { state.stepIndex }
    public var totalStepCount: Int { state.totalSteps }
    public var stepSummaryText: String { stepLabel.stringValue }
    public var escHintText: String { escCapsuleLabel.stringValue }

    // GPU-composited drawing layers
    private let highlightLayer = CAShapeLayer()
    private let cursorGlowLayer = CAShapeLayer()
    private let cursorArrowLayer = CAShapeLayer()

    // Native AppKit floating HUD banner (top-centered translucent pill)
    private let bannerEffectView = NSVisualEffectView()
    private let statusDotView = NSView()
    private let stepLabel = NSTextField(labelWithString: "")
    private let progressTrackView = NSView()
    private let progressFillView = NSView()
    private var progressFillWidthConstraint: NSLayoutConstraint?
    private let escCapsuleContainer = NSView()
    private let escCapsuleLabel = NSTextField(labelWithString: "按 Esc 立即接管")

    public override var isFlipped: Bool {
        // Align origin to top-left (0, 0) to match CDP / web viewport coordinates 1:1.
        true
    }

    public override var acceptsFirstResponder: Bool {
        false
    }

    /// Always returns `nil` so mouse clicks, hovers, drags, and scrolls pass completely through.
    public override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }

    public override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setupOverlay()
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    private func setupOverlay() {
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        isHidden = true
        alphaValue = 0.0

        guard let rootLayer = layer else { return }
        rootLayer.masksToBounds = false

        // 1. Target element pulsing highlight box
        highlightLayer.fillColor = NSColor.systemBlue.withAlphaComponent(0.14).cgColor
        highlightLayer.strokeColor = NSColor.systemBlue.withAlphaComponent(0.88).cgColor
        highlightLayer.lineWidth = 2.5
        highlightLayer.lineJoin = .round
        highlightLayer.isHidden = true
        rootLayer.addSublayer(highlightLayer)

        // 2. Translucent cursor halo + vector arrow pointer
        cursorGlowLayer.path = CGPath(ellipseIn: CGRect(x: -14, y: -14, width: 28, height: 28), transform: nil)
        cursorGlowLayer.fillColor = NSColor.systemTeal.withAlphaComponent(0.24).cgColor
        cursorGlowLayer.strokeColor = NSColor.systemBlue.withAlphaComponent(0.65).cgColor
        cursorGlowLayer.lineWidth = 1.5
        cursorGlowLayer.isHidden = true
        rootLayer.addSublayer(cursorGlowLayer)

        let arrowPath = CGMutablePath()
        arrowPath.move(to: CGPoint(x: 0, y: 0))
        arrowPath.addLine(to: CGPoint(x: 0, y: 18))
        arrowPath.addLine(to: CGPoint(x: 5, y: 13.5))
        arrowPath.addLine(to: CGPoint(x: 9, y: 21))
        arrowPath.addLine(to: CGPoint(x: 11.8, y: 19.6))
        arrowPath.addLine(to: CGPoint(x: 7.8, y: 12.2))
        arrowPath.addLine(to: CGPoint(x: 14, y: 12.2))
        arrowPath.closeSubpath()

        cursorArrowLayer.path = arrowPath
        cursorArrowLayer.fillColor = NSColor.systemBlue.withAlphaComponent(0.92).cgColor
        cursorArrowLayer.strokeColor = NSColor.white.withAlphaComponent(0.95).cgColor
        cursorArrowLayer.lineWidth = 1.4
        cursorArrowLayer.shadowColor = NSColor.black.cgColor
        cursorArrowLayer.shadowOpacity = 0.28
        cursorArrowLayer.shadowRadius = 4.0
        cursorArrowLayer.shadowOffset = CGSize(width: 0, height: 2)
        cursorArrowLayer.isHidden = true
        rootLayer.addSublayer(cursorArrowLayer)

        // 3. Top HUD banner with step progress & prominent Esc takeover pill
        setupHudBanner()
    }

    private func setupHudBanner() {
        bannerEffectView.material = .hudWindow
        bannerEffectView.blendingMode = .withinWindow
        bannerEffectView.state = .active
        bannerEffectView.wantsLayer = true
        bannerEffectView.layer?.cornerRadius = 14
        bannerEffectView.layer?.masksToBounds = true
        bannerEffectView.layer?.borderWidth = 1.0
        bannerEffectView.layer?.borderColor = NSColor.separatorColor.withAlphaComponent(0.55).cgColor
        bannerEffectView.translatesAutoresizingMaskIntoConstraints = false

        statusDotView.wantsLayer = true
        statusDotView.layer?.cornerRadius = 4
        statusDotView.layer?.backgroundColor = NSColor.systemBlue.cgColor
        statusDotView.translatesAutoresizingMaskIntoConstraints = false

        stepLabel.font = NSFont.systemFont(ofSize: 12.5, weight: .semibold)
        stepLabel.textColor = .labelColor
        stepLabel.lineBreakMode = .byTruncatingTail
        stepLabel.translatesAutoresizingMaskIntoConstraints = false

        progressTrackView.wantsLayer = true
        progressTrackView.layer?.cornerRadius = 2
        progressTrackView.layer?.backgroundColor = NSColor.quaternaryLabelColor.cgColor
        progressTrackView.translatesAutoresizingMaskIntoConstraints = false

        progressFillView.wantsLayer = true
        progressFillView.layer?.cornerRadius = 2
        progressFillView.layer?.backgroundColor = NSColor.systemBlue.cgColor
        progressFillView.translatesAutoresizingMaskIntoConstraints = false
        progressTrackView.addSubview(progressFillView)

        escCapsuleContainer.wantsLayer = true
        escCapsuleContainer.layer?.cornerRadius = 10
        escCapsuleContainer.layer?.backgroundColor = NSColor.systemOrange.withAlphaComponent(0.22).cgColor
        escCapsuleContainer.layer?.borderWidth = 1.0
        escCapsuleContainer.layer?.borderColor = NSColor.systemRed.withAlphaComponent(0.75).cgColor
        escCapsuleContainer.translatesAutoresizingMaskIntoConstraints = false

        escCapsuleLabel.font = NSFont.systemFont(ofSize: 11.5, weight: .bold)
        escCapsuleLabel.textColor = .systemRed
        escCapsuleLabel.translatesAutoresizingMaskIntoConstraints = false
        escCapsuleContainer.addSubview(escCapsuleLabel)

        addSubview(bannerEffectView)
        bannerEffectView.addSubview(statusDotView)
        bannerEffectView.addSubview(stepLabel)
        bannerEffectView.addSubview(progressTrackView)
        bannerEffectView.addSubview(escCapsuleContainer)

        let fillWidth = progressFillView.widthAnchor.constraint(equalToConstant: 0)
        progressFillWidthConstraint = fillWidth

        NSLayoutConstraint.activate([
            bannerEffectView.topAnchor.constraint(equalTo: topAnchor, constant: 12),
            bannerEffectView.centerXAnchor.constraint(equalTo: centerXAnchor),
            bannerEffectView.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, constant: -32),
            bannerEffectView.heightAnchor.constraint(equalToConstant: 42),

            statusDotView.leadingAnchor.constraint(equalTo: bannerEffectView.leadingAnchor, constant: 12),
            statusDotView.centerYAnchor.constraint(equalTo: bannerEffectView.centerYAnchor),
            statusDotView.widthAnchor.constraint(equalToConstant: 8),
            statusDotView.heightAnchor.constraint(equalToConstant: 8),

            stepLabel.leadingAnchor.constraint(equalTo: statusDotView.trailingAnchor, constant: 8),
            stepLabel.topAnchor.constraint(equalTo: bannerEffectView.topAnchor, constant: 6),
            stepLabel.trailingAnchor.constraint(lessThanOrEqualTo: escCapsuleContainer.leadingAnchor, constant: -12),

            progressTrackView.leadingAnchor.constraint(equalTo: stepLabel.leadingAnchor),
            progressTrackView.topAnchor.constraint(equalTo: stepLabel.bottomAnchor, constant: 4),
            progressTrackView.widthAnchor.constraint(equalToConstant: 180),
            progressTrackView.heightAnchor.constraint(equalToConstant: 4),

            progressFillView.leadingAnchor.constraint(equalTo: progressTrackView.leadingAnchor),
            progressFillView.topAnchor.constraint(equalTo: progressTrackView.topAnchor),
            progressFillView.bottomAnchor.constraint(equalTo: progressTrackView.bottomAnchor),
            fillWidth,

            escCapsuleContainer.trailingAnchor.constraint(equalTo: bannerEffectView.trailingAnchor, constant: -10),
            escCapsuleContainer.centerYAnchor.constraint(equalTo: bannerEffectView.centerYAnchor),
            escCapsuleContainer.leadingAnchor.constraint(greaterThanOrEqualTo: progressTrackView.trailingAnchor, constant: 12),
            escCapsuleContainer.heightAnchor.constraint(equalToConstant: 24),

            escCapsuleLabel.leadingAnchor.constraint(equalTo: escCapsuleContainer.leadingAnchor, constant: 8),
            escCapsuleLabel.trailingAnchor.constraint(equalTo: escCapsuleContainer.trailingAnchor, constant: -8),
            escCapsuleLabel.centerYAnchor.constraint(equalTo: escCapsuleContainer.centerYAnchor),
        ])
    }

    // MARK: - Public State Transitions

    /// Presents or updates the active agent cursor, target highlight pulse box, and step progress HUD.
    public func presentStep(
        stepIndex: Int,
        totalSteps: Int,
        summary: String,
        cursorPoint: CGPoint? = nil,
        highlightRect: CGRect? = nil,
        targetLabel: String? = nil,
        animated: Bool = true
    ) {
        let clampedTotal = max(totalSteps, 1)
        let clampedStep = min(max(stepIndex, 1), clampedTotal)
        let formattedSummary = "步驟 \(clampedStep) / \(clampedTotal)：\(summary)"

        let effectiveCursorPoint: CGPoint?
        if let cursorPoint {
            effectiveCursorPoint = cursorPoint
        } else if let highlightRect {
            effectiveCursorPoint = CGPoint(x: highlightRect.midX, y: highlightRect.midY)
        } else {
            effectiveCursorPoint = nil
        }

        state = LiveActionOverlayState(
            isActive: true,
            stepIndex: clampedStep,
            totalSteps: clampedTotal,
            actionSummary: summary,
            cursorPoint: effectiveCursorPoint,
            highlightRect: highlightRect,
            targetLabel: targetLabel,
            escHintText: "按 Esc 立即接管"
        )

        stepLabel.stringValue = formattedSummary
        escCapsuleLabel.stringValue = state.escHintText

        let ratio = CGFloat(clampedStep) / CGFloat(clampedTotal)
        progressFillWidthConstraint?.constant = 180.0 * min(max(ratio, 0.0), 1.0)

        let shouldAnimate = animated && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        updateCursorLayer(to: effectiveCursorPoint, animated: shouldAnimate)
        updateHighlightLayer(to: highlightRect, animated: shouldAnimate)

        if isHidden || alphaValue < 0.99 {
            isHidden = false
            if shouldAnimate {
                PrismMotion.animate(duration: PrismMotion.fastDuration) {
                    self.animator().alphaValue = 1.0
                }
            } else {
                alphaValue = 1.0
            }
        }
    }

    /// Gracefully fades out and clears all visual indicators when an agent finishes normally.
    public func dismiss(animated: Bool = true) {
        let shouldAnimate = animated && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if !shouldAnimate {
            dismissImmediately()
            return
        }

        state = .inactive
        highlightLayer.removeAnimation(forKey: Self.pulseAnimationKey)
        PrismMotion.animate(duration: PrismMotion.fastDuration, changes: {
            self.animator().alphaValue = 0.0
        }, completion: { [weak self] in
            guard let self, !self.state.isActive else { return }
            self.clearVisualLayersNow()
        })
    }

    /// Synchronous zero-latency dismissal invoked during hardware `Esc` 100ms takeover.
    public func dismissImmediately() {
        state = .inactive
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        clearVisualLayersNow()
        alphaValue = 0.0
        isHidden = true
        CATransaction.commit()
    }

    // MARK: - Layer Updates

    private func updateCursorLayer(to point: CGPoint?, animated: Bool) {
        CATransaction.begin()
        CATransaction.setDisableActions(!animated)
        CATransaction.setAnimationDuration(PrismMotion.fastDuration)
        CATransaction.setAnimationTimingFunction(
            CAMediaTimingFunction(controlPoints: 0.2, 0.0, 0.0, 1.0)
        )

        if let point {
            cursorGlowLayer.isHidden = false
            cursorArrowLayer.isHidden = false
            cursorGlowLayer.position = point
            cursorArrowLayer.position = point
        } else {
            cursorGlowLayer.isHidden = true
            cursorArrowLayer.isHidden = true
        }
        CATransaction.commit()
    }

    private func updateHighlightLayer(to rect: CGRect?, animated: Bool) {
        CATransaction.begin()
        CATransaction.setDisableActions(!animated)
        CATransaction.setAnimationDuration(PrismMotion.fastDuration)

        if let rect, !rect.isEmpty {
            let roundedPath = CGPath(
                roundedRect: rect,
                cornerWidth: 6,
                cornerHeight: 6,
                transform: nil
            )
            highlightLayer.path = roundedPath
            highlightLayer.isHidden = false

            if animated {
                if highlightLayer.animation(forKey: Self.pulseAnimationKey) == nil {
                    let pulse = CABasicAnimation(keyPath: "opacity")
                    pulse.fromValue = 1.0
                    pulse.toValue = 0.45
                    pulse.duration = 0.55
                    pulse.autoreverses = true
                    pulse.repeatCount = .infinity
                    pulse.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                    highlightLayer.add(pulse, forKey: Self.pulseAnimationKey)
                }
            } else {
                highlightLayer.removeAnimation(forKey: Self.pulseAnimationKey)
                highlightLayer.opacity = 1.0
            }
        } else {
            highlightLayer.removeAnimation(forKey: Self.pulseAnimationKey)
            highlightLayer.path = nil
            highlightLayer.isHidden = true
        }
        CATransaction.commit()
    }

    private func clearVisualLayersNow() {
        highlightLayer.removeAnimation(forKey: Self.pulseAnimationKey)
        highlightLayer.path = nil
        highlightLayer.isHidden = true
        cursorGlowLayer.isHidden = true
        cursorArrowLayer.isHidden = true
        stepLabel.stringValue = ""
        progressFillWidthConstraint?.constant = 0
        isHidden = true
        alphaValue = 0.0
    }
}
