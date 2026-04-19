import UIKit

/// Precision-cursor overlay — the signature iPad VNC interaction.
///
/// The ghost cursor floats above the finger (44pt in screen space), with a
/// dashed connector pointing down. When the user lifts, the click lands at
/// the ghost location — not under the obscuring finger. A crosshair inside
/// a soft-haloed ring makes the click target unambiguous.
///
/// Visual fidelity:
/// - Uses the *remote* OS cursor image when provided (macOS pointer, Windows
///   cursor, X11 theme), falling back to a hand-drawn arrow glyph. This
///   makes the experience feel native to whatever's being remoted.
/// - Inverse-scales against `zoomScale` so the ghost is a consistent
///   ~28pt on screen regardless of canvas zoom.
/// - Spring-in on show (300ms), quick fade on hide (180ms).
/// - `pulse()` plays a ring-expansion animation to acknowledge a click.
@MainActor
public final class PrecisionCursorLayer: UIView {
    public static let offsetScreenPoints: CGFloat = 44

    public var zoomScale: CGFloat = 1 { didSet { setNeedsLayout() } }
    public private(set) var isShowing = false
    /// When false, the ghost sits directly under the finger (no offset) —
    /// used for initial touch-down so a quick tap lands at the finger.
    /// Transitions to true once the finger has moved past the engage
    /// threshold; target then floats to `offsetScreenPoints` above finger.
    public private(set) var isPrecisionEngaged = false
    /// True while a click-and-hold drag is active. Drives the orange
    /// halo tint so the user can see they are actively dragging.
    public private(set) var isDragActive = false

    /// Server-reported cursor. Takes precedence over the fallback arrow
    /// when non-nil.
    public var remoteCursorImage: CGImage? {
        didSet {
            if let image = remoteCursorImage {
                ghostImageView.image = UIImage(cgImage: image)
                ghostImageView.isHidden = false
                fallbackShapeLayer.isHidden = true
            } else {
                ghostImageView.image = nil
                ghostImageView.isHidden = true
                fallbackShapeLayer.isHidden = false
            }
            setNeedsLayout()
        }
    }

    public private(set) var fingerPointInContent: CGPoint = .zero
    public private(set) var targetPointInContent: CGPoint = .zero

    private let ghostImageView = UIImageView()
    private let fallbackShapeLayer = CAShapeLayer()
    private let haloLayer = CAShapeLayer()
    private let crosshairLayer = CAShapeLayer()
    private let connectorLayer = CAShapeLayer()
    private let pulseLayer = CAShapeLayer()
    /// Arming ring — a progress arc that fills 0 → 1 during a long-press
    /// hold, giving a clear visual cue that a drag is about to engage.
    /// Completes into a satisfying snap when the drag actually arms; fades
    /// out instead if the user lifts early.
    private let armRingLayer = CAShapeLayer()

    public init() {
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        backgroundColor = .clear

        layer.addSublayer(connectorLayer)
        layer.addSublayer(haloLayer)
        layer.addSublayer(armRingLayer)
        layer.addSublayer(crosshairLayer)
        layer.addSublayer(fallbackShapeLayer)
        layer.addSublayer(pulseLayer)
        addSubview(ghostImageView)

        connectorLayer.strokeColor = UIColor.systemBlue.withAlphaComponent(0.7).cgColor
        connectorLayer.fillColor = UIColor.clear.cgColor
        connectorLayer.lineCap = .round

        haloLayer.fillColor = UIColor.systemBlue.withAlphaComponent(0.12).cgColor
        haloLayer.strokeColor = UIColor.systemBlue.withAlphaComponent(0.9).cgColor
        haloLayer.shadowColor = UIColor.systemBlue.cgColor
        haloLayer.shadowOpacity = 0.35
        haloLayer.shadowRadius = 4
        haloLayer.shadowOffset = .zero

        crosshairLayer.strokeColor = UIColor.white.cgColor
        crosshairLayer.fillColor = UIColor.clear.cgColor
        crosshairLayer.lineCap = .round

        fallbackShapeLayer.fillColor = UIColor.white.cgColor
        fallbackShapeLayer.strokeColor = UIColor.black.withAlphaComponent(0.8).cgColor
        fallbackShapeLayer.isHidden = true

        pulseLayer.fillColor = UIColor.clear.cgColor
        pulseLayer.strokeColor = UIColor.systemBlue.cgColor
        pulseLayer.opacity = 0

        armRingLayer.fillColor = UIColor.clear.cgColor
        armRingLayer.strokeColor = UIColor.systemOrange.withAlphaComponent(0.95).cgColor
        armRingLayer.lineCap = .round
        armRingLayer.strokeEnd = 0
        armRingLayer.opacity = 0

        ghostImageView.contentMode = .scaleAspectFit
        ghostImageView.isHidden = true

        alpha = 0
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) not supported") }

    // MARK: - Public API

    public func show(fingerInContent finger: CGPoint) {
        fingerPointInContent = finger
        isPrecisionEngaged = false
        targetPointInContent = finger // no offset on initial touch-down
        if !isShowing {
            isShowing = true
            setNeedsLayout()
            springIn()
        } else {
            setNeedsLayout()
        }
    }

    public func update(fingerInContent finger: CGPoint) {
        fingerPointInContent = finger
        targetPointInContent = isPrecisionEngaged ? offsetTarget(from: finger) : finger
        setNeedsLayout()
    }

    /// Flip the ghost into "precision" mode where the target floats above
    /// the finger. Called once the finger has travelled past the engage
    /// threshold — a single tap never engages, so plain taps land at the
    /// finger position.
    public func engagePrecision() {
        guard !isPrecisionEngaged else { return }
        isPrecisionEngaged = true
        targetPointInContent = offsetTarget(from: fingerPointInContent)
        UIView.animate(withDuration: 0.18, delay: 0,
                       options: [.curveEaseOut, .beginFromCurrentState]) {
            self.setNeedsLayout()
            self.layoutIfNeeded()
        }
    }

    public func showTrackpad(targetInContent target: CGPoint) {
        fingerPointInContent = target
        targetPointInContent = target
        isPrecisionEngaged = false
        if !isShowing {
            isShowing = true
            setNeedsLayout()
            springIn()
        } else {
            setNeedsLayout()
        }
    }

    public func hide() {
        isShowing = false
        isPrecisionEngaged = false
        setDragActive(false)
        cancelArming(animated: false)
        fadeOut()
    }

    // MARK: - Drag / arming state

    /// Animate the arming ring from 0 → 1 over `duration`, but only after
    /// a short visibility delay — a plain tap (fingers up well before
    /// the drag-arm threshold) should not flash the ring at all. The
    /// `beginTime` offset buys ~120ms of silence; the opacity starts at
    /// 0 and gets flipped to 1 at the same instant the stroke starts.
    public func beginArming(duration: TimeInterval) {
        armRingLayer.removeAllAnimations()
        armRingLayer.opacity = 0
        armRingLayer.strokeEnd = 0

        let visibilityDelay: CFTimeInterval = 0.12
        let sweepDuration = max(0.05, duration - visibilityDelay)
        let startTime = CACurrentMediaTime() + visibilityDelay

        let stroke = CABasicAnimation(keyPath: "strokeEnd")
        stroke.fromValue = 0
        stroke.toValue = 1
        stroke.duration = sweepDuration
        stroke.beginTime = startTime
        stroke.fillMode = .forwards
        stroke.isRemovedOnCompletion = false
        stroke.timingFunction = CAMediaTimingFunction(name: .easeOut)
        armRingLayer.add(stroke, forKey: "arm")

        // Step-fade the opacity in at the same instant the stroke begins,
        // so quick taps never show the ring.
        let fadeIn = CABasicAnimation(keyPath: "opacity")
        fadeIn.fromValue = 0
        fadeIn.toValue = 1
        fadeIn.duration = 0.08
        fadeIn.beginTime = startTime
        fadeIn.fillMode = .forwards
        fadeIn.isRemovedOnCompletion = false
        armRingLayer.add(fadeIn, forKey: "arm-fade-in")
    }

    /// Arming completed — flash and hand off to the drag-active halo.
    public func completeArming() {
        armRingLayer.removeAnimation(forKey: "arm")
        UIView.animate(withDuration: 0.2, animations: { [self] in
            // Fade the ring out as the halo takes over.
            armRingLayer.opacity = 0
        })
    }

    public func cancelArming(animated: Bool) {
        armRingLayer.removeAnimation(forKey: "arm")
        armRingLayer.removeAnimation(forKey: "arm-fade-in")
        if animated {
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = armRingLayer.presentation()?.opacity ?? armRingLayer.opacity
            fade.toValue = 0
            fade.duration = 0.15
            armRingLayer.add(fade, forKey: "fade")
        }
        armRingLayer.opacity = 0
        armRingLayer.strokeEnd = 0
    }

    /// Flip the halo palette into drag-active (orange) mode and back. A
    /// short pulse on engage draws the eye so the user feels the hand-off
    /// from "arming" to "I'm now dragging."
    public func setDragActive(_ active: Bool) {
        guard active != isDragActive else { return }
        isDragActive = active
        if active {
            haloLayer.fillColor = UIColor.systemOrange.withAlphaComponent(0.18).cgColor
            haloLayer.strokeColor = UIColor.systemOrange.withAlphaComponent(0.95).cgColor
            haloLayer.shadowColor = UIColor.systemOrange.cgColor
            haloLayer.shadowOpacity = 0.45
            connectorLayer.strokeColor = UIColor.systemOrange.withAlphaComponent(0.75).cgColor
            pulse(at: targetPointInContent)
        } else {
            haloLayer.fillColor = UIColor.systemBlue.withAlphaComponent(0.12).cgColor
            haloLayer.strokeColor = UIColor.systemBlue.withAlphaComponent(0.9).cgColor
            haloLayer.shadowColor = UIColor.systemBlue.cgColor
            haloLayer.shadowOpacity = 0.35
            connectorLayer.strokeColor = UIColor.systemBlue.withAlphaComponent(0.7).cgColor
        }
    }

    /// Play a click-acknowledge ring-pulse at an explicit point. Safe to
    /// call while the ghost cursor is hidden — uses its own layer.
    public func pulse(at point: CGPoint) {
        let inverseScale = 1.0 / max(zoomScale, 0.01)
        let startRadius: CGFloat = 8 * inverseScale
        let endRadius: CGFloat = 32 * inverseScale

        let startPath = UIBezierPath(
            arcCenter: point, radius: startRadius,
            startAngle: 0, endAngle: .pi * 2, clockwise: true
        ).cgPath
        let endPath = UIBezierPath(
            arcCenter: point, radius: endRadius,
            startAngle: 0, endAngle: .pi * 2, clockwise: true
        ).cgPath

        pulseLayer.path = startPath
        pulseLayer.lineWidth = 2 * inverseScale

        let scaleAnim = CABasicAnimation(keyPath: "path")
        scaleAnim.fromValue = startPath
        scaleAnim.toValue = endPath

        let fadeAnim = CABasicAnimation(keyPath: "opacity")
        fadeAnim.fromValue = 0.9
        fadeAnim.toValue = 0.0

        let group = CAAnimationGroup()
        group.animations = [scaleAnim, fadeAnim]
        group.duration = 0.45
        group.timingFunction = CAMediaTimingFunction(name: .easeOut)
        group.fillMode = .forwards
        group.isRemovedOnCompletion = true

        pulseLayer.add(group, forKey: "pulse")
    }

    // MARK: - Layout

    public override func layoutSubviews() {
        super.layoutSubviews()

        let inverseScale = 1.0 / max(zoomScale, 0.01)
        let haloRadius: CGFloat = 16 * inverseScale
        let crosshairLength: CGFloat = 6 * inverseScale
        let ghostSide: CGFloat = 26 * inverseScale

        // Halo at target
        haloLayer.path = UIBezierPath(
            arcCenter: targetPointInContent,
            radius: haloRadius,
            startAngle: 0, endAngle: .pi * 2, clockwise: true
        ).cgPath
        haloLayer.lineWidth = 1.5 * inverseScale
        haloLayer.shadowRadius = 4 * inverseScale

        // Arm ring sits just outside the halo and sweeps clockwise
        // from 12 o'clock, so the fill direction reads as "time passing."
        let armRadius = haloRadius + 4 * inverseScale
        let armPath = UIBezierPath(
            arcCenter: targetPointInContent,
            radius: armRadius,
            startAngle: -.pi / 2,
            endAngle: .pi * 1.5,
            clockwise: true
        )
        armRingLayer.path = armPath.cgPath
        armRingLayer.lineWidth = 2.5 * inverseScale

        // Crosshair at target
        let crosshairPath = UIBezierPath()
        crosshairPath.move(to: CGPoint(x: targetPointInContent.x - crosshairLength, y: targetPointInContent.y))
        crosshairPath.addLine(to: CGPoint(x: targetPointInContent.x + crosshairLength, y: targetPointInContent.y))
        crosshairPath.move(to: CGPoint(x: targetPointInContent.x, y: targetPointInContent.y - crosshairLength))
        crosshairPath.addLine(to: CGPoint(x: targetPointInContent.x, y: targetPointInContent.y + crosshairLength))
        crosshairLayer.path = crosshairPath.cgPath
        crosshairLayer.lineWidth = 1.5 * inverseScale

        // Connector finger → ghost
        let connectorPath = UIBezierPath()
        connectorPath.move(to: fingerPointInContent)
        connectorPath.addLine(to: targetPointInContent)
        connectorLayer.path = connectorPath.cgPath
        connectorLayer.lineWidth = 1.2 * inverseScale
        connectorLayer.lineDashPattern = [
            NSNumber(value: Double(3 * inverseScale)),
            NSNumber(value: Double(4 * inverseScale))
        ]

        // Remote cursor image: hotspot-aligned with targetPoint
        ghostImageView.bounds = CGRect(x: 0, y: 0, width: ghostSide, height: ghostSide)
        ghostImageView.center = CGPoint(
            x: targetPointInContent.x + ghostSide * 0.35,
            y: targetPointInContent.y + ghostSide * 0.35
        )

        // Fallback hand-drawn arrow
        if !fallbackShapeLayer.isHidden {
            fallbackShapeLayer.path = Self.arrowCursorPath(at: targetPointInContent, scale: inverseScale).cgPath
            fallbackShapeLayer.lineWidth = 1 * inverseScale
        }
    }

    // MARK: - Helpers

    private func offsetTarget(from finger: CGPoint) -> CGPoint {
        CGPoint(x: finger.x, y: finger.y - Self.offsetScreenPoints / max(zoomScale, 0.01))
    }

    /// Classic arrow pointer (Mac-style). Returns a filled/stroked path
    /// rooted at `origin` as the hotspot, scaled by `scale`.
    private static func arrowCursorPath(at origin: CGPoint, scale: CGFloat) -> UIBezierPath {
        let path = UIBezierPath()
        let s = scale
        let pts: [CGPoint] = [
            CGPoint(x: 0, y: 0),
            CGPoint(x: 0, y: 16 * s),
            CGPoint(x: 4 * s, y: 12 * s),
            CGPoint(x: 7 * s, y: 18 * s),
            CGPoint(x: 9 * s, y: 17 * s),
            CGPoint(x: 6 * s, y: 11 * s),
            CGPoint(x: 11 * s, y: 11 * s)
        ]
        path.move(to: CGPoint(x: origin.x + pts[0].x, y: origin.y + pts[0].y))
        for p in pts.dropFirst() {
            path.addLine(to: CGPoint(x: origin.x + p.x, y: origin.y + p.y))
        }
        path.close()
        return path
    }

    private func springIn() {
        transform = CGAffineTransform(scaleX: 0.6, y: 0.6)
        UIView.animate(
            withDuration: 0.32,
            delay: 0,
            usingSpringWithDamping: 0.65,
            initialSpringVelocity: 0.4,
            options: [.beginFromCurrentState, .allowUserInteraction]
        ) {
            self.alpha = 1
            self.transform = .identity
        }
    }

    private func fadeOut() {
        UIView.animate(withDuration: 0.18, delay: 0, options: [.beginFromCurrentState, .curveEaseIn]) {
            self.alpha = 0
        } completion: { _ in
            if !self.isShowing { self.transform = .identity }
        }
    }
}
