import UIKit

/// Transparent overlay that sits atop the Metal framebuffer inside the
/// zoomable scroll-view content. Owns all pointer gesture recognizers and
/// translates them into VNC input events via the session controller.
///
/// Gesture arbitration with the enclosing UIScrollView:
/// - Single-finger pan stays here (precision cursor movement / drag).
/// - Two-finger pan is claimed by the scroll view to pan the zoomed canvas.
/// - Pinch is claimed by the scroll view for zoom.
/// - Taps stay here.
///
/// The actual precision-cursor rendering (ghost cursor above finger,
/// dotted connector) is handled by `PrecisionCursorLayer`, attached as a
/// sublayer here. This view is responsible for gesture logic only.
@MainActor
public final class PointerOverlayView: UIView {
    public enum InputMode: Sendable { case touch, trackpad }

    public var session: VNCSessionController? {
        didSet { resetState() }
    }
    public var inputMode: InputMode = .touch {
        didSet { if inputMode != oldValue { resetState() } }
    }
    /// Framebuffer content size in points (native pixels). Used to clamp
    /// virtual cursor position and validate hit tests.
    public var framebufferSize: CGSize = .zero {
        didSet { resetState() }
    }

    /// Precision-cursor layer. Added as a subview of this overlay so it
    /// shares the content-view coord space and zoom transform.
    public let precisionCursor = PrecisionCursorLayer()

    private let singleTap = UITapGestureRecognizer()
    private let twoFingerTap = UITapGestureRecognizer()
    private let longPress = UILongPressGestureRecognizer()
    private let pan = UIPanGestureRecognizer()
    private let hover = UIHoverGestureRecognizer()

    // Trackpad-mode virtual cursor state
    private var virtualCursor: CGPoint = .zero
    private var isDragging = false

    public init() {
        super.init(frame: .zero)
        backgroundColor = .clear
        isMultipleTouchEnabled = true
        isUserInteractionEnabled = true

        singleTap.numberOfTapsRequired = 1
        singleTap.numberOfTouchesRequired = 1
        singleTap.addTarget(self, action: #selector(handleSingleTap(_:)))
        addGestureRecognizer(singleTap)

        twoFingerTap.numberOfTapsRequired = 1
        twoFingerTap.numberOfTouchesRequired = 2
        twoFingerTap.addTarget(self, action: #selector(handleTwoFingerTap(_:)))
        addGestureRecognizer(twoFingerTap)
        singleTap.require(toFail: twoFingerTap)

        longPress.minimumPressDuration = 0.35
        longPress.addTarget(self, action: #selector(handleLongPress(_:)))
        addGestureRecognizer(longPress)

        pan.minimumNumberOfTouches = 1
        pan.maximumNumberOfTouches = 1
        pan.addTarget(self, action: #selector(handlePan(_:)))
        pan.require(toFail: singleTap)
        pan.require(toFail: twoFingerTap)
        addGestureRecognizer(pan)

        hover.addTarget(self, action: #selector(handleHover(_:)))
        addGestureRecognizer(hover)

        addInteraction(UIPointerInteraction(delegate: nil))

        precisionCursor.translatesAutoresizingMaskIntoConstraints = false
        addSubview(precisionCursor)
    }

    public override func layoutSubviews() {
        super.layoutSubviews()
        precisionCursor.frame = bounds
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) not supported") }

    // MARK: - Gesture handlers

    @objc private func handleSingleTap(_ gr: UITapGestureRecognizer) {
        guard let session else { return }
        let target = clickTarget(forTouch: gr.location(in: self))
        guard let fb = framebufferPoint(target) else { return }
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        precisionCursor.pulse(at: target)
        session.sendMouse(button: .left, down: true, x: fb.x, y: fb.y)
        session.sendMouse(button: .left, down: false, x: fb.x, y: fb.y)
    }

    @objc private func handleTwoFingerTap(_ gr: UITapGestureRecognizer) {
        guard let session else { return }
        let target = clickTarget(forTouch: gr.location(in: self))
        guard let fb = framebufferPoint(target) else { return }
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        precisionCursor.pulse(at: target)
        session.sendMouse(button: .right, down: true, x: fb.x, y: fb.y)
        session.sendMouse(button: .right, down: false, x: fb.x, y: fb.y)
    }

    @objc private func handleLongPress(_ gr: UILongPressGestureRecognizer) {
        guard let session else { return }
        let target = clickTarget(forTouch: gr.location(in: self))
        guard let fb = framebufferPoint(target) else { return }
        switch gr.state {
        case .began:
            isDragging = true
            UIImpactFeedbackGenerator(style: .rigid).impactOccurred()
            session.sendMouse(button: .left, down: true, x: fb.x, y: fb.y)
        case .changed:
            session.sendPointerMove(x: fb.x, y: fb.y)
        case .ended, .cancelled, .failed:
            if isDragging {
                session.sendMouse(button: .left, down: false, x: fb.x, y: fb.y)
                isDragging = false
            }
        default:
            break
        }
    }

    @objc private func handlePan(_ gr: UIPanGestureRecognizer) {
        guard let session else { return }

        switch inputMode {
        case .touch:
            // Precision cursor: ghost hovers above finger. Cursor tracks the
            // ghost; the click is committed at the ghost location on release.
            let fingerContent = gr.location(in: self)
            switch gr.state {
            case .began:
                precisionCursor.show(fingerInContent: fingerContent)
                if let fb = framebufferPoint(precisionCursor.targetPointInContent) {
                    session.sendPointerMove(x: fb.x, y: fb.y)
                }
            case .changed:
                precisionCursor.update(fingerInContent: fingerContent)
                if let fb = framebufferPoint(precisionCursor.targetPointInContent) {
                    session.sendPointerMove(x: fb.x, y: fb.y)
                }
            case .ended:
                let target = precisionCursor.targetPointInContent
                precisionCursor.hide()
                guard let fb = framebufferPoint(target) else { return }
                if !isDragging {
                    precisionCursor.pulse(at: target)
                    session.sendMouse(button: .left, down: true, x: fb.x, y: fb.y)
                    session.sendMouse(button: .left, down: false, x: fb.x, y: fb.y)
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                }
            case .cancelled, .failed:
                precisionCursor.hide()
            default:
                break
            }

        case .trackpad:
            // Relative: pan delta drives the virtual cursor, scaled by
            // sensitivity. Cursor stays visible between gestures so
            // subsequent tap-to-click lands on the last pointed target.
            let delta = gr.translation(in: self)
            gr.setTranslation(.zero, in: self)
            let sensitivity: CGFloat = 1.4
            virtualCursor.x = max(0, min(framebufferSize.width - 1, virtualCursor.x + delta.x * sensitivity))
            virtualCursor.y = max(0, min(framebufferSize.height - 1, virtualCursor.y + delta.y * sensitivity))
            precisionCursor.showTrackpad(targetInContent: virtualCursor)
            if let fb = framebufferPoint(virtualCursor) {
                session.sendPointerMove(x: fb.x, y: fb.y)
            }
        }
    }

    @objc private func handleHover(_ gr: UIHoverGestureRecognizer) {
        guard let session else { return }
        guard let fb = framebufferPoint(gr.location(in: self)) else { return }
        session.sendPointerMove(x: fb.x, y: fb.y)
    }

    // MARK: - Coordinate helpers

    /// Given a raw touch point, return the click-target point in this
    /// view's coordinates. In touch mode this offsets the finger point
    /// upward by `PrecisionCursorLayer.offsetPt` during an active drag, so
    /// the click lands at the ghost location rather than under the finger.
    private func clickTarget(forTouch touchPoint: CGPoint) -> CGPoint {
        switch inputMode {
        case .touch:
            // Precision cursor lives in this view's coord space already.
            return precisionCursor.isShowing ? precisionCursor.targetPointInContent : touchPoint
        case .trackpad:
            return virtualCursor
        }
    }

    /// Map a point in our (content-view / framebuffer-native) coords to
    /// UInt16 framebuffer pixel coords, clamped to bounds.
    private func framebufferPoint(_ p: CGPoint) -> (x: UInt16, y: UInt16)? {
        guard framebufferSize.width > 0, framebufferSize.height > 0 else { return nil }
        let x = max(0, min(framebufferSize.width - 1, p.x))
        let y = max(0, min(framebufferSize.height - 1, p.y))
        return (UInt16(clamping: Int(x.rounded())), UInt16(clamping: Int(y.rounded())))
    }

    private func resetState() {
        isDragging = false
        virtualCursor = CGPoint(x: framebufferSize.width / 2, y: framebufferSize.height / 2)
        precisionCursor.hide()
    }
}
