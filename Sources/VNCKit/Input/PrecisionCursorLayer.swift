import UIKit

/// Precision-cursor overlay that floats above the finger with a dotted
/// connector pointing down. The ghost cursor tracks the user's finger but
/// sits `offsetScreenPoints` above it, so when the user lifts the click
/// fires at the ghost location — never under the obscuring finger.
///
/// This is the interaction that wins awards. It's also the reason every
/// serious VNC client on iPad has a precision mode.
///
/// Layout: lives inside the zoomable content view (framebuffer coord
/// space). To keep the ghost the same physical size no matter how the
/// user zooms, `zoomScale` is pushed in on every scroll-view update and
/// used to size the ghost + connector inversely.
@MainActor
public final class PrecisionCursorLayer: UIView {
    /// Screen-space offset (in UIKit points) of the ghost above the
    /// finger. 44pt ≈ Apple's minimum touch-target; enough to clear a
    /// typical fingertip while keeping context obvious.
    public static let offsetScreenPoints: CGFloat = 44

    public var zoomScale: CGFloat = 1 {
        didSet { setNeedsLayout() }
    }
    public private(set) var isShowing: Bool = false

    /// Finger location in this view's coord space (content / framebuffer).
    private(set) var fingerPointInContent: CGPoint = .zero
    /// Ghost / click-target location in this view's coord space.
    private(set) var targetPointInContent: CGPoint = .zero

    private let ghostImageView = UIImageView()
    private let connectorLayer = CAShapeLayer()
    private let ringLayer = CAShapeLayer()

    public init() {
        super.init(frame: .zero)
        isUserInteractionEnabled = false // transparent to touches
        backgroundColor = .clear
        layer.addSublayer(connectorLayer)
        layer.addSublayer(ringLayer)
        addSubview(ghostImageView)

        connectorLayer.strokeColor = UIColor.systemBlue.withAlphaComponent(0.85).cgColor
        connectorLayer.fillColor = UIColor.clear.cgColor
        connectorLayer.lineCap = .round
        connectorLayer.lineDashPattern = [3, 4] as [NSNumber]

        ringLayer.fillColor = UIColor.clear.cgColor
        ringLayer.strokeColor = UIColor.systemBlue.cgColor
        ringLayer.lineWidth = 2

        ghostImageView.contentMode = .scaleAspectFit
        ghostImageView.image = Self.defaultGhostImage()

        alpha = 0
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) not supported") }

    // MARK: - Public API (touch mode)

    public func show(fingerInContent finger: CGPoint) {
        fingerPointInContent = finger
        targetPointInContent = CGPoint(
            x: finger.x,
            y: finger.y - Self.offsetScreenPoints / max(zoomScale, 0.01)
        )
        isShowing = true
        setNeedsLayout()
        fadeIn()
    }

    public func update(fingerInContent finger: CGPoint) {
        fingerPointInContent = finger
        targetPointInContent = CGPoint(
            x: finger.x,
            y: finger.y - Self.offsetScreenPoints / max(zoomScale, 0.01)
        )
        setNeedsLayout()
    }

    // MARK: - Public API (trackpad mode)

    public func showTrackpad(targetInContent target: CGPoint) {
        fingerPointInContent = target
        targetPointInContent = target
        isShowing = true
        setNeedsLayout()
        fadeIn()
    }

    public func hide() {
        isShowing = false
        fadeOut()
    }

    // MARK: - Drawing

    public override func layoutSubviews() {
        super.layoutSubviews()

        // Size ghost & rings inversely proportional to zoom so they look
        // the same on screen regardless of scale.
        let inverseScale = 1.0 / max(zoomScale, 0.01)
        let ghostSide: CGFloat = 28 * inverseScale
        let ringRadius: CGFloat = 18 * inverseScale
        let fingerRingRadius: CGFloat = 22 * inverseScale

        ghostImageView.bounds = CGRect(x: 0, y: 0, width: ghostSide, height: ghostSide)
        ghostImageView.center = targetPointInContent

        ringLayer.path = UIBezierPath(
            arcCenter: targetPointInContent,
            radius: ringRadius,
            startAngle: 0, endAngle: .pi * 2, clockwise: true
        ).cgPath
        ringLayer.lineWidth = 2 * inverseScale

        // Dotted connector finger → ghost
        let path = UIBezierPath()
        path.move(to: fingerPointInContent)
        path.addLine(to: targetPointInContent)
        connectorLayer.path = path.cgPath
        connectorLayer.lineWidth = 1.5 * inverseScale
        connectorLayer.lineDashPattern = [
            NSNumber(value: Double(3 * inverseScale)),
            NSNumber(value: Double(4 * inverseScale))
        ]

        // Faint ring at finger position for feedback
        let fingerRing = UIBezierPath(
            arcCenter: fingerPointInContent,
            radius: fingerRingRadius,
            startAngle: 0, endAngle: .pi * 2, clockwise: true
        )
        fingerRing.append(path)
    }

    private func fadeIn() {
        UIView.animate(withDuration: 0.12, delay: 0, options: [.beginFromCurrentState, .curveEaseOut]) {
            self.alpha = 1
        }
    }

    private func fadeOut() {
        UIView.animate(withDuration: 0.18, delay: 0, options: [.beginFromCurrentState, .curveEaseIn]) {
            self.alpha = 0
        }
    }

    // MARK: - Overlay integration

    /// Returns the ghost target in the *caller* view's coord space. Used
    /// by `PointerOverlayView` to turn a finger touch into a click target
    /// for VNC pixel coords.
    public func targetInSuper(of other: UIView) -> CGPoint {
        guard let superview else { return targetPointInContent }
        return superview.convert(targetPointInContent, to: other)
    }

    // MARK: - Assets

    private static func defaultGhostImage() -> UIImage? {
        // Use SF Symbol cursor glyph, tinted to match the ring. This
        // auto-scales with the image view's bounds.
        let config = UIImage.SymbolConfiguration(paletteColors: [
            .systemBlue, .white
        ])
        return UIImage(systemName: "cursorarrow.click.badge.clock", withConfiguration: config)
            ?? UIImage(systemName: "cursorarrow", withConfiguration: config)
    }
}
