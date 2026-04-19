import UIKit

/// Transparent overlay that sits atop the Metal framebuffer inside the
/// zoomable scroll-view content. Owns all pointer gesture recognizers and
/// translates them into VNC input events via the session controller.
///
/// Gesture arbitration with the enclosing UIScrollView:
/// - Single-finger pan stays here (precision cursor movement / drag).
/// - Two-finger pan is mode-dependent:
///   • At fit-to-screen zoom (nothing to pan locally), it is translated
///     into VNC mouse-wheel events at the last-known cursor point.
///   • When zoomed in (contentSize > viewport), the enclosing scroll view
///     wins and pans the canvas. `scrollViewShouldBeginPanning` below
///     decides the hand-off so both gestures can coexist.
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
    private let scrollPan = UIPanGestureRecognizer()
    private let hover = UIHoverGestureRecognizer()

    /// Weak back-pointer to the enclosing scroll view; used to decide
    /// whether a two-finger drag belongs to canvas pan (zoomed in) or
    /// remote wheel (fit). Wired by `SessionCanvasUIView` on setup.
    public weak var enclosingScrollView: UIScrollView?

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
    /// How long a single-finger press must be stationary before the
    /// drag-arm completes and a mouse-down is latched. Tuned to feel
    /// snappy — anything longer reads as "laggy" on iPad.
    private let dragArmDuration: TimeInterval = 0.28
    /// Finger-travel budget allowed during the arming window. If the
    /// user moves farther than this before arming completes, arming is
    /// aborted and the gesture is treated as a pan, not a drag.
    private let dragArmMovementBudget: CGFloat = 10

    // Two-finger wheel-scroll state.
    /// Accumulated vertical/horizontal translation since the last wheel
    /// step emission. Reset on each gesture .began.
    private var scrollAccumulator: CGSize = .zero
    /// Points of finger travel that map to one wheel-tick. Calibrated
    /// so a natural 2-finger flick produces ~3–6 wheel clicks, matching
    /// macOS trackpad feel.
    private let wheelPointsPerStep: CGFloat = 18
    /// Last framebuffer point we forwarded to the remote. Wheel events
    /// target this — matches the mouse model ("scroll under cursor").
    private var lastFBPoint: (x: UInt16, y: UInt16)?
    /// Whether the current 2-finger pan is being treated as a remote
    /// scroll. Decided at .began based on zoom state.
    private var wheelModeActive = false

    // Haptic engines for wheel ticks. Prepared on-demand because
    // UISelectionFeedbackGenerator is significantly cheaper to fire
    // repeatedly than an UIImpactFeedbackGenerator at 30+Hz.
    private let wheelHaptic = UISelectionFeedbackGenerator()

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

        // UILongPress still drives the drag-begin callback itself, but we
        // use `dragArmDuration` so it fires in sync with the arming-ring
        // animation the user is watching. Allowed motion is kept tight so
        // an accidental brush doesn't latch a drag on top of a tap.
        longPress.minimumPressDuration = dragArmDuration
        longPress.allowableMovement = dragArmMovementBudget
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

        scrollPan.minimumNumberOfTouches = 2
        scrollPan.maximumNumberOfTouches = 2
        scrollPan.addTarget(self, action: #selector(handleScrollPan(_:)))
        // Two-finger tap should win over pan when the user just taps —
        // pan only fires after measurable translation, so this is mostly
        // defensive but it avoids a stray wheel tick on a right-click.
        scrollPan.require(toFail: twoFingerTap)
        addGestureRecognizer(scrollPan)

        hover.addTarget(self, action: #selector(handleHover(_:)))
        addGestureRecognizer(hover)

        // Delegate governs simultaneous recognition and wheel/pan hand-off.
        for gr in [pan, scrollPan, longPress, singleTap, twoFingerTap] as [UIGestureRecognizer] {
            gr.delegate = self
        }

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
        VNCLog.input.debug("PointerOverlay didMoveToWindow window=\(self.window != nil ? "yes" : "no", privacy: .public)")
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
        guard window != nil else {
            VNCLog.input.debug("PointerOverlay claim: no window, skipping")
            return
        }
        if isFirstResponder {
            return
        }
        let thief = UIResponder.currentFirstResponder
        let ok = becomeFirstResponder()
        VNCLog.input.debug("PointerOverlay claim: prev FR=\(String(describing: thief.map { type(of: $0) }), privacy: .public) becomeFR=\(ok ? "true" : "false", privacy: .public) isFR=\(self.isFirstResponder ? "true" : "false", privacy: .public)")
    }

    public override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        VNCLog.input.debug("pressesBegan count=\(presses.count, privacy: .public) FR=\(self.isFirstResponder ? "yes" : "no", privacy: .public)")
        var handledAny = false
        for press in presses {
            let hid = press.key?.keyCode.rawValue ?? 0
            let chars = press.key?.characters ?? ""
            if let code = VNCKeyMapping.map(press) {
                VNCLog.input.debug("  → hid=\(hid, privacy: .public) chars=\(chars, privacy: .public) → keysym=0x\(String(code.rawValue, radix: 16), privacy: .public) DOWN")
                session?.sendKey(code, down: true)
                handledAny = true
            } else {
                VNCLog.input.debug("  unmapped hid=\(hid, privacy: .public) chars=\(chars, privacy: .public)")
            }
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
        // Tapping the canvas should claim keyboard focus, matching the
        // convention of every other iOS app where interacting with a
        // surface establishes it as the keyboard target. Defensive against
        // cases where `didMoveToWindow`'s deferred claim never stuck.
        claimKeyboardFocusIfNeeded()
        VNCLog.input.debug("touchesBegan count=\(touches.count, privacy: .public) inputMode=\(String(describing: self.inputMode), privacy: .public) isDragging=\(self.isDragging ? "yes" : "no", privacy: .public)")
        guard inputMode == .touch, touches.count == 1, let touch = touches.first else { return }
        let p = touch.location(in: self)
        touchDownPoint = p
        // Show cursor at finger position WITHOUT offset. Precision offset
        // kicks in only after the user starts dragging past the engage
        // threshold — that way a plain tap clicks exactly at the finger.
        precisionCursor.show(fingerInContent: p)
        // Start the arming ring in lock-step with UILongPressGestureRecognizer.
        // If the user taps/lifts before dragArmDuration, cancelArming runs
        // in touchesEnded/Cancelled; if they dwell, the long-press fires
        // .began and we completeArming + set drag-active halo.
        precisionCursor.beginArming(duration: dragArmDuration)
        VNCLog.input.debug("arm-begin at (\(Int(p.x), privacy: .public),\(Int(p.y), privacy: .public)) dur=\(self.dragArmDuration, privacy: .public)s")
    }

    public override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesCancelled(touches, with: event)
        VNCLog.input.debug("touchesCancelled count=\(touches.count, privacy: .public) isDragging=\(self.isDragging ? "yes" : "no", privacy: .public)")
        releaseAnyStuckDrag()
        touchDownPoint = nil
        precisionCursor.cancelArming(animated: true)
        precisionCursor.hide()
    }

    public override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesEnded(touches, with: event)
        VNCLog.input.debug("touchesEnded count=\(touches.count, privacy: .public) isDragging=\(self.isDragging ? "yes" : "no", privacy: .public)")
        // Belt-and-suspenders: if a long-press drag is in flight, make sure
        // we emit the mouse-up even if `handleLongPress(.ended)` hasn't
        // fired yet. A stranded mouse-down on the remote is destructive
        // (the cursor keeps dragging arbitrary windows), so erring toward
        // "release early" is safer than waiting for the gesture recognizer.
        if isDragging {
            VNCLog.input.notice("touchesEnded releasing stuck drag before gesture callback")
            releaseAnyStuckDrag()
            precisionCursor.setDragActive(false)
        }
        touchDownPoint = nil
        if inputMode == .touch {
            precisionCursor.cancelArming(animated: true)
            precisionCursor.hide()
        }
    }

    // MARK: - Gesture handlers

    @objc private func handleSingleTap(_ gr: UITapGestureRecognizer) {
        let rawLoc = gr.location(in: self)
        VNCLog.input.debug("singleTap raw=(\(Int(rawLoc.x), privacy: .public),\(Int(rawLoc.y), privacy: .public)) isDragging=\(self.isDragging ? "yes" : "no", privacy: .public) fbSize=\(Int(self.framebufferSize.width), privacy: .public)x\(Int(self.framebufferSize.height), privacy: .public) session=\(self.session != nil ? "set" : "nil", privacy: .public)")
        guard let session else { return }
        // A stray singleTap during an active drag would emit an extra
        // down→up pair and confuse the server. UITap typically fails if
        // the finger moves past its slop, but log + skip defensively.
        guard !isDragging else {
            VNCLog.input.notice("singleTap suppressed: drag already active")
            return
        }
        let target = rawLoc
        guard let fb = framebufferPoint(target) else {
            VNCLog.input.error("framebufferPoint returned nil — framebufferSize probably 0")
            return
        }
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        precisionCursor.pulse(at: target)
        session.sendMouse(button: .left, down: true, x: fb.x, y: fb.y)
        session.sendMouse(button: .left, down: false, x: fb.x, y: fb.y)
        lastFBPoint = (fb.x, fb.y)
    }

    @objc private func handleTwoFingerTap(_ gr: UITapGestureRecognizer) {
        guard let session else { return }
        let target = gr.location(in: self)
        guard let fb = framebufferPoint(target) else { return }
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        precisionCursor.pulse(at: target)
        session.sendMouse(button: .right, down: true, x: fb.x, y: fb.y)
        session.sendMouse(button: .right, down: false, x: fb.x, y: fb.y)
        lastFBPoint = (fb.x, fb.y)
    }

    @objc private func handleLongPress(_ gr: UILongPressGestureRecognizer) {
        guard let session else { return }
        let rawLoc = gr.location(in: self)
        let target = clickTarget(forTouch: rawLoc)
        guard let fb = framebufferPoint(target) else {
            VNCLog.input.error("longPress state=\(String(describing: gr.state), privacy: .public) DROPPED: framebufferPoint nil")
            return
        }
        switch gr.state {
        case .began:
            isDragging = true
            lastDragPoint = (fb.x, fb.y)
            lastFBPoint = (fb.x, fb.y)
            UIImpactFeedbackGenerator(style: .rigid).impactOccurred()
            precisionCursor.completeArming()
            precisionCursor.setDragActive(true)
            VNCLog.input.debug("drag-begin raw=(\(Int(rawLoc.x), privacy: .public),\(Int(rawLoc.y), privacy: .public)) fb=(\(fb.x, privacy: .public),\(fb.y, privacy: .public)) → mask=left DOWN")
            session.sendMouse(button: .left, down: true, x: fb.x, y: fb.y)
        case .changed:
            lastDragPoint = (fb.x, fb.y)
            lastFBPoint = (fb.x, fb.y)
            VNCLog.input.debug("drag-move(lp) raw=(\(Int(rawLoc.x), privacy: .public),\(Int(rawLoc.y), privacy: .public)) fb=(\(fb.x, privacy: .public),\(fb.y, privacy: .public)) mask=left")
            session.sendPointerMove(x: fb.x, y: fb.y)
        case .ended:
            VNCLog.input.debug("drag-end(lp.ended) fb=(\(fb.x, privacy: .public),\(fb.y, privacy: .public)) wasDragging=\(self.isDragging ? "yes" : "no", privacy: .public)")
            releaseAnyStuckDrag()
            precisionCursor.setDragActive(false)
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
        case .cancelled, .failed:
            VNCLog.input.notice("drag-end(lp.\(String(describing: gr.state), privacy: .public)) fb=(\(fb.x, privacy: .public),\(fb.y, privacy: .public)) wasDragging=\(self.isDragging ? "yes" : "no", privacy: .public)")
            releaseAnyStuckDrag()
            precisionCursor.setDragActive(false)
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
            case .began:
                VNCLog.input.debug("pan.began finger=(\(Int(fingerContent.x), privacy: .public),\(Int(fingerContent.y), privacy: .public)) isDragging=\(self.isDragging ? "yes" : "no", privacy: .public)")
                fallthrough
            case .changed:
                // Once a drag is latched via long-press, the click target
                // must stay under the finger for the rest of the gesture.
                // Engaging the 44pt precision offset mid-drag would yank
                // whatever is being dragged 44pt upward and feels broken.
                if !precisionCursor.isPrecisionEngaged,
                   !isDragging,
                   let origin = touchDownPoint {
                    let dx = fingerContent.x - origin.x
                    let dy = fingerContent.y - origin.y
                    let distance = (dx * dx + dy * dy).squareRoot()
                    if distance >= precisionEngageThreshold {
                        // Any precision movement means the user is panning,
                        // not arming a drag — kill the ring so it doesn't
                        // keep sweeping during a cursor move.
                        precisionCursor.cancelArming(animated: true)
                        precisionCursor.engagePrecision()
                    }
                }
                precisionCursor.update(fingerInContent: fingerContent)
                if let fb = framebufferPoint(precisionCursor.targetPointInContent) {
                    if isDragging {
                        VNCLog.input.debug("drag-move(pan) fb=(\(fb.x, privacy: .public),\(fb.y, privacy: .public)) mask=left")
                        lastDragPoint = (fb.x, fb.y)
                    }
                    session.sendPointerMove(x: fb.x, y: fb.y)
                    lastFBPoint = (fb.x, fb.y)
                }
            case .ended:
                let wasPrecisionMove = precisionCursor.isPrecisionEngaged
                let target = precisionCursor.targetPointInContent
                VNCLog.input.debug("pan.ended finger=(\(Int(fingerContent.x), privacy: .public),\(Int(fingerContent.y), privacy: .public)) isDragging=\(self.isDragging ? "yes" : "no", privacy: .public) precision=\(wasPrecisionMove ? "yes" : "no", privacy: .public)")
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
                    lastFBPoint = (fb.x, fb.y)
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                }
            case .cancelled, .failed:
                VNCLog.input.notice("pan.\(String(describing: gr.state), privacy: .public) isDragging=\(self.isDragging ? "yes" : "no", privacy: .public) → releasing stuck drag")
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
                lastFBPoint = (fb.x, fb.y)
            }
        }
    }

    /// Two-finger pan → remote mouse wheel, but only when there is nothing
    /// to pan locally. When zoomed in, we bail and let the enclosing
    /// `UIScrollView` take the gesture instead — that way zoomed canvas
    /// panning still works with 2 fingers without inventing a 3-finger
    /// gesture users would never discover.
    @objc private func handleScrollPan(_ gr: UIPanGestureRecognizer) {
        guard let session else { return }

        switch gr.state {
        case .began:
            // `gestureRecognizerShouldBegin` below only permits this to
            // transition to .began when wheel mode is appropriate, so by
            // the time we get here the decision is already made.
            wheelModeActive = true
            scrollAccumulator = .zero
            // Cancel any in-flight precision-cursor/arming state — the
            // user has switched intent to scrolling.
            precisionCursor.cancelArming(animated: true)
            if inputMode == .touch, !isDragging {
                precisionCursor.hide()
                touchDownPoint = nil
            }
            wheelHaptic.prepare()

        case .changed:
            guard wheelModeActive else { return }
            let t = gr.translation(in: self)
            gr.setTranslation(.zero, in: self)
            scrollAccumulator.width += t.x
            scrollAccumulator.height += t.y
            emitWheelSteps(at: wheelAnchorPoint(for: gr), session: session)

        case .ended, .cancelled, .failed:
            if wheelModeActive {
                // Flush any residual fractional delta so a slow partial
                // scroll still produces one tick of response. Feels more
                // responsive than silently discarding the remainder.
                emitWheelSteps(at: wheelAnchorPoint(for: gr), session: session)
            }
            wheelModeActive = false
            scrollAccumulator = .zero

        default: break
        }
    }

    /// Where to pin wheel events. Prefer the last-known cursor position
    /// (so scroll goes to the window the user last clicked / moved over),
    /// falling back to the gesture midpoint so first-time scroll still
    /// targets something reasonable.
    private func wheelAnchorPoint(for gr: UIPanGestureRecognizer) -> (x: UInt16, y: UInt16) {
        if let p = lastFBPoint { return p }
        guard gr.numberOfTouches >= 2 else {
            return framebufferPoint(gr.location(in: self))
                ?? (UInt16(framebufferSize.width / 2), UInt16(framebufferSize.height / 2))
        }
        let p1 = gr.location(ofTouch: 0, in: self)
        let p2 = gr.location(ofTouch: 1, in: self)
        let mid = CGPoint(x: (p1.x + p2.x) / 2, y: (p1.y + p2.y) / 2)
        return framebufferPoint(mid)
            ?? (UInt16(framebufferSize.width / 2), UInt16(framebufferSize.height / 2))
    }

    /// Drain the scroll accumulator into concrete wheel-step events. Uses
    /// a natural-scroll convention: finger moves DOWN → content moves
    /// down → wheel up (matches iOS default).
    private func emitWheelSteps(at anchor: (x: UInt16, y: UInt16), session: VNCSessionController) {
        var emitted = 0
        while scrollAccumulator.height >= wheelPointsPerStep {
            session.sendWheel(.up, x: anchor.x, y: anchor.y, steps: 1)
            scrollAccumulator.height -= wheelPointsPerStep
            emitted += 1
        }
        while scrollAccumulator.height <= -wheelPointsPerStep {
            session.sendWheel(.down, x: anchor.x, y: anchor.y, steps: 1)
            scrollAccumulator.height += wheelPointsPerStep
            emitted += 1
        }
        while scrollAccumulator.width >= wheelPointsPerStep {
            session.sendWheel(.left, x: anchor.x, y: anchor.y, steps: 1)
            scrollAccumulator.width -= wheelPointsPerStep
            emitted += 1
        }
        while scrollAccumulator.width <= -wheelPointsPerStep {
            session.sendWheel(.right, x: anchor.x, y: anchor.y, steps: 1)
            scrollAccumulator.width += wheelPointsPerStep
            emitted += 1
        }
        if emitted > 0 { wheelHaptic.selectionChanged() }
    }

    /// True when we should translate 2-finger pan into remote wheel events.
    /// False when the canvas is visibly larger than the viewport — in that
    /// case the user is better served by the scroll view panning locally.
    private func shouldSendWheelEvents() -> Bool {
        guard let sv = enclosingScrollView else { return true }
        // fitToScreen sets zoomScale exactly to minimumZoomScale; 0.1%
        // slack absorbs rounding in the zoom/pinch path without bleeding
        // into visibly-zoomed states.
        return sv.zoomScale <= sv.minimumZoomScale * 1.001
    }

    @objc private func handleHover(_ gr: UIHoverGestureRecognizer) {
        guard let session else { return }
        guard let fb = framebufferPoint(gr.location(in: self)) else { return }
        session.sendPointerMove(x: fb.x, y: fb.y)
        lastFBPoint = (fb.x, fb.y)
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
        lastFBPoint = nil
        scrollAccumulator = .zero
        wheelModeActive = false
        precisionCursor.cancelArming(animated: false)
        precisionCursor.setDragActive(false)
        precisionCursor.hide()
    }

    /// Emit a mouse-up if a long-press drag is in flight. Called on touch
    /// cancellation, session swap, and gesture end paths — defensive
    /// because a stranded mouse-down on the remote host is destructive
    /// (cursor drags arbitrary windows until the user disconnects).
    ///
    /// Idempotent: guarded by `isDragging`, so multiple release paths
    /// (touchesEnded + handleLongPress(.ended), etc.) won't double-emit.
    private func releaseAnyStuckDrag() {
        guard isDragging else { return }
        isDragging = false
        if let session, let p = lastDragPoint {
            VNCLog.input.debug("drag-end releaseStuckDrag fb=(\(p.x, privacy: .public),\(p.y, privacy: .public)) → mask=none UP")
            session.sendMouse(button: .left, down: false, x: p.x, y: p.y)
        } else {
            VNCLog.input.notice("releaseStuckDrag: no session/lastDragPoint — skipping UP")
        }
        lastDragPoint = nil
    }
}

// MARK: - First-responder diagnostics

/// Ask UIKit who currently holds first responder. Used in logs when
/// `becomeFirstResponder()` returns false — knowing which class is the
/// "thief" is the single most informative signal.
extension UIResponder {
    nonisolated(unsafe) private static weak var _capturedFirstResponder: UIResponder?

    static var currentFirstResponder: UIResponder? {
        _capturedFirstResponder = nil
        UIApplication.shared.sendAction(
            #selector(UIResponder._captureFirstResponder),
            to: nil, from: nil, for: nil
        )
        return _capturedFirstResponder
    }

    @objc private func _captureFirstResponder() {
        UIResponder._capturedFirstResponder = self
    }
}

// MARK: - UIGestureRecognizerDelegate

extension PointerOverlayView: UIGestureRecognizerDelegate {
    /// Gate the 2-finger scroll pan: it only starts when we've decided
    /// the canvas has nothing to pan locally. When zoomed in the scroll
    /// view's own pan wins, which is exactly what the user expects.
    public override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        if gestureRecognizer === scrollPan {
            return shouldSendWheelEvents()
        }
        return super.gestureRecognizerShouldBegin(gestureRecognizer)
    }

    /// Allow long-press and single-finger pan to track the same touch
    /// simultaneously. Without this, iOS picks one and the drag ends up
    /// either (a) tracking finger movement but skipping the mouse-down,
    /// or (b) latching a mouse-down that never follows the finger.
    public func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer
    ) -> Bool {
        let pair: Set<ObjectIdentifier> = [ObjectIdentifier(gestureRecognizer), ObjectIdentifier(other)]
        let longPressID = ObjectIdentifier(longPress)
        let panID = ObjectIdentifier(pan)
        if pair.contains(longPressID) && pair.contains(panID) { return true }
        // Coexist with scroll view's own pinch so pinch-to-zoom still
        // works if the user pinches during a 2-finger pan.
        if gestureRecognizer === scrollPan, other is UIPinchGestureRecognizer { return true }
        return false
    }
}
