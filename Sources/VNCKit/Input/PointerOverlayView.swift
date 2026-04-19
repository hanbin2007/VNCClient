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
    /// Last framebuffer coord we forwarded during a drag — used to emit
    /// a clean mouse-up if the drag is cancelled unexpectedly (scroll
    /// view pinch taking over, phone call, etc.).
    private var lastDragPoint: (x: UInt16, y: UInt16)?
    /// Where the current single-finger touch began, in content coords.
    /// Used to measure how far the finger has moved so we only switch to
    /// "precision ghost above finger" once the user is clearly dragging.
    private var touchDownPoint: CGPoint?
    /// Movement threshold in points before we engage precision mode.
    /// 12pt ≈ 1/6 of Apple's 44pt touch target — enough to distinguish a
    /// deliberate drag from finger jitter on a tap.
    private let precisionEngageThreshold: CGFloat = 12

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
        // Deliberately do NOT require single-tap to fail — that would
        // delay pan activation past the tap-recognition threshold (~10pt
        // of movement), which makes the precision cursor pop in late.
        // Touch-down is handled in `touchesBegan(_:with:)` to place the
        // ghost immediately.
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

    // MARK: - Hardware keyboard via UIKit responder chain
    //
    // SwiftUI's `.onKeyPress` requires the SwiftUI view to hold focus, which
    // is unreliable when the content is a UIViewRepresentable with its own
    // gestures + a sibling UITextField. We instead claim first responder on
    // this view and handle `pressesBegan`/`pressesEnded` directly — the
    // UIKit responder chain ignores SwiftUI focus state, so keystrokes
    // always land here as long as this view is in the window and the soft
    // keyboard's text field isn't actively taking focus.

    public override var canBecomeFirstResponder: Bool { true }

    public override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil {
            // Defer so we don't race with SwiftUI's own responder setup
            // during the initial layout pass.
            DispatchQueue.main.async { [weak self] in
                self?.claimKeyboardFocusIfNeeded()
            }
        }
    }

    /// Take first responder unless something else (typically the soft
    /// keyboard's hidden text field) is already holding it intentionally.
    public func claimKeyboardFocusIfNeeded() {
        guard window != nil, !isFirstResponder else { return }
        _ = becomeFirstResponder()
    }

    public override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        var handledAny = false
        for press in presses {
            guard let code = VNCKeyMapping.map(press) else { continue }
            session?.sendKey(code, down: true)
            handledAny = true
        }
        // Forward anything unmapped so the system can still process it
        // (e.g. screenshot shortcuts, system-reserved combos).
        if !handledAny {
            super.pressesBegan(presses, with: event)
        }
    }

    public override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        var handledAny = false
        for press in presses {
            guard let code = VNCKeyMapping.map(press) else { continue }
            session?.sendKey(code, down: false)
            handledAny = true
        }
        if !handledAny {
            super.pressesEnded(presses, with: event)
        }
    }

    public override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        // Mirror `pressesEnded` so a cancelled press doesn't leave a stuck
        // key-down on the remote host.
        for press in presses {
            guard let code = VNCKeyMapping.map(press) else { continue }
            session?.sendKey(code, down: false)
        }
        super.pressesCancelled(presses, with: event)
    }

    // MARK: - Immediate touch-down (precision cursor must not lag)

    /// Show the precision ghost the instant a finger lands, before the
    /// pan recognizer has decided it isn't a tap. `touchesBegan` fires
    /// synchronously with the hit; pan gestures wait on their own
    /// recognition threshold and would pop the ghost in late.
    public override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesBegan(touches, with: event)
        guard inputMode == .touch, touches.count == 1, let touch = touches.first else { return }
        let p = touch.location(in: self)
        touchDownPoint = p
        // Show cursor at finger position WITHOUT offset. Precision offset
        // kicks in only after the user starts dragging past the engage
        // threshold — that way a plain tap clicks exactly at the finger.
        precisionCursor.show(fingerInContent: p)
    }

    public override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesCancelled(touches, with: event)
        releaseAnyStuckDrag()
        touchDownPoint = nil
        precisionCursor.hide()
    }

    public override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesEnded(touches, with: event)
        touchDownPoint = nil
        if inputMode == .touch {
            precisionCursor.hide()
        }
    }

    // MARK: - Gesture handlers

    @objc private func handleSingleTap(_ gr: UITapGestureRecognizer) {
        let rawLoc = gr.location(in: self)
        VNCLog.input.debug("singleTap raw=(\(Int(rawLoc.x), privacy: .public),\(Int(rawLoc.y), privacy: .public)) fbSize=\(Int(self.framebufferSize.width), privacy: .public)x\(Int(self.framebufferSize.height), privacy: .public) session=\(self.session != nil ? "set" : "nil", privacy: .public)")
        guard let session else { return }
        let target = rawLoc
        guard let fb = framebufferPoint(target) else {
            VNCLog.input.error("framebufferPoint returned nil — framebufferSize probably 0")
            return
        }
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        precisionCursor.pulse(at: target)
        VNCLog.input.debug("→ sendMouse left at \(fb.x, privacy: .public),\(fb.y, privacy: .public)")
        session.sendMouse(button: .left, down: true, x: fb.x, y: fb.y)
        session.sendMouse(button: .left, down: false, x: fb.x, y: fb.y)
    }

    @objc private func handleTwoFingerTap(_ gr: UITapGestureRecognizer) {
        guard let session else { return }
        let target = gr.location(in: self)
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
            lastDragPoint = (fb.x, fb.y)
            UIImpactFeedbackGenerator(style: .rigid).impactOccurred()
            session.sendMouse(button: .left, down: true, x: fb.x, y: fb.y)
        case .changed:
            lastDragPoint = (fb.x, fb.y)
            session.sendPointerMove(x: fb.x, y: fb.y)
        case .ended, .cancelled, .failed:
            releaseAnyStuckDrag()
        default:
            break
        }
    }

    @objc private func handlePan(_ gr: UIPanGestureRecognizer) {
        guard let session else { return }

        switch inputMode {
        case .touch:
            // touchesBegan already placed the cursor under the finger with
            // NO offset. On each move, check if we've crossed the engage
            // threshold; once engaged the target floats 44pt above.
            let fingerContent = gr.location(in: self)
            switch gr.state {
            case .began, .changed:
                if !precisionCursor.isPrecisionEngaged,
                   let origin = touchDownPoint {
                    let dx = fingerContent.x - origin.x
                    let dy = fingerContent.y - origin.y
                    if (dx * dx + dy * dy).squareRoot() >= precisionEngageThreshold {
                        precisionCursor.engagePrecision()
                    }
                }
                precisionCursor.update(fingerInContent: fingerContent)
                if let fb = framebufferPoint(precisionCursor.targetPointInContent) {
                    session.sendPointerMove(x: fb.x, y: fb.y)
                    if isDragging { lastDragPoint = (fb.x, fb.y) }
                }
            case .ended:
                let wasPrecisionMove = precisionCursor.isPrecisionEngaged
                let target = precisionCursor.targetPointInContent
                precisionCursor.hide()
                touchDownPoint = nil
                guard let fb = framebufferPoint(target) else { return }
                // Only commit a click on pan-end if the user actually
                // engaged precision (dragged). Plain taps are handled by
                // handleSingleTap and MUST NOT double-fire here.
                if !isDragging, wasPrecisionMove {
                    precisionCursor.pulse(at: target)
                    session.sendMouse(button: .left, down: true, x: fb.x, y: fb.y)
                    session.sendMouse(button: .left, down: false, x: fb.x, y: fb.y)
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                }
            case .cancelled, .failed:
                releaseAnyStuckDrag()
                touchDownPoint = nil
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
        releaseAnyStuckDrag()
        virtualCursor = CGPoint(x: framebufferSize.width / 2, y: framebufferSize.height / 2)
        precisionCursor.hide()
    }

    /// Emit a mouse-up if a long-press drag is in flight. Called on touch
    /// cancellation, session swap, and gesture end paths — defensive
    /// because a stranded mouse-down on the remote host is destructive
    /// (cursor drags arbitrary windows until the user disconnects).
    private func releaseAnyStuckDrag() {
        guard isDragging else { return }
        isDragging = false
        if let session, let p = lastDragPoint {
            session.sendMouse(button: .left, down: false, x: p.x, y: p.y)
        }
        lastDragPoint = nil
    }
}
