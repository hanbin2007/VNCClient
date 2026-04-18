import UIKit
import SwiftUI

/// Hosts touch & indirect-pointer gesture recognizers and translates them
/// into VNC mouse events on the attached session controller.
///
/// Coordinate convention: the view's bounds are the aspect-fit canvas from
/// `VNCMetalFramebufferView`. We compute the same letterbox rect here and
/// map touches into the framebuffer pixel space before forwarding.
///
/// Gesture mapping (touch):
/// - Single-finger tap: left click at tap point
/// - Two-finger tap: right click
/// - Drag with one finger: move pointer (no button)
/// - Press-and-drag (long-press then move): left-button drag
/// - Two-finger pan: vertical/horizontal wheel scroll
/// - Pinch: native UIScrollView zoom (wraps this view at a higher level)
///
/// Indirect pointer (iPadOS 13.4+ trackpad / mouse) is handled via
/// `UIPointerInteraction` and `UIHoverGestureRecognizer`, which report
/// absolute coordinates and physical button presses directly.
@MainActor
public final class VNCPointerInputView: UIView {
    public var session: VNCSessionController? {
        didSet { clearPointer() }
    }

    private let longPress = UILongPressGestureRecognizer()
    private let twoFingerTap = UITapGestureRecognizer()
    private let pan = UIPanGestureRecognizer()
    private let twoFingerPan = UIPanGestureRecognizer()
    private let singleTap = UITapGestureRecognizer()

    private var isLeftButtonHeld = false
    private var lastForwardedPoint: CGPoint?

    public init() {
        super.init(frame: .zero)
        backgroundColor = .clear
        isMultipleTouchEnabled = true

        singleTap.numberOfTapsRequired = 1
        singleTap.numberOfTouchesRequired = 1
        singleTap.addTarget(self, action: #selector(handleSingleTap(_:)))
        addGestureRecognizer(singleTap)

        twoFingerTap.numberOfTapsRequired = 1
        twoFingerTap.numberOfTouchesRequired = 2
        twoFingerTap.addTarget(self, action: #selector(handleTwoFingerTap(_:)))
        addGestureRecognizer(twoFingerTap)
        singleTap.require(toFail: twoFingerTap)

        pan.minimumNumberOfTouches = 1
        pan.maximumNumberOfTouches = 1
        pan.addTarget(self, action: #selector(handleOneFingerPan(_:)))
        // A finger that jitters a few pixels on lift-off shouldn't fire
        // both a tap and a pan — tap wins, pan only takes over if tap fails.
        pan.require(toFail: singleTap)
        addGestureRecognizer(pan)

        twoFingerPan.minimumNumberOfTouches = 2
        twoFingerPan.maximumNumberOfTouches = 2
        twoFingerPan.addTarget(self, action: #selector(handleTwoFingerPan(_:)))
        addGestureRecognizer(twoFingerPan)

        longPress.minimumPressDuration = 0.4
        longPress.addTarget(self, action: #selector(handleLongPress(_:)))
        addGestureRecognizer(longPress)

        let hover = UIHoverGestureRecognizer(target: self, action: #selector(handleHover(_:)))
        addGestureRecognizer(hover)

        // Indirect pointer support — iPadOS shows the system mouse cursor
        // while we forward absolute coords.
        let pointerInteraction = UIPointerInteraction(delegate: nil)
        addInteraction(pointerInteraction)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) not supported") }

    // MARK: - Gesture handlers

    @objc private func handleSingleTap(_ gr: UITapGestureRecognizer) {
        guard let session, let fb = framebufferPoint(from: gr.location(in: self)) else { return }
        session.sendMouse(button: .left, down: true, x: fb.x, y: fb.y)
        session.sendMouse(button: .left, down: false, x: fb.x, y: fb.y)
    }

    @objc private func handleTwoFingerTap(_ gr: UITapGestureRecognizer) {
        guard let session, let fb = framebufferPoint(from: gr.location(in: self)) else { return }
        session.sendMouse(button: .right, down: true, x: fb.x, y: fb.y)
        session.sendMouse(button: .right, down: false, x: fb.x, y: fb.y)
    }

    @objc private func handleOneFingerPan(_ gr: UIPanGestureRecognizer) {
        guard let session, let fb = framebufferPoint(from: gr.location(in: self)) else { return }
        switch gr.state {
        case .began, .changed:
            if isLeftButtonHeld {
                session.sendMouse(button: .left, down: true, x: fb.x, y: fb.y)
            } else {
                session.sendPointerMove(x: fb.x, y: fb.y)
            }
        case .ended, .cancelled, .failed:
            if isLeftButtonHeld {
                session.sendMouse(button: .left, down: false, x: fb.x, y: fb.y)
                isLeftButtonHeld = false
            }
        default:
            break
        }
    }

    @objc private func handleTwoFingerPan(_ gr: UIPanGestureRecognizer) {
        guard let session, let fb = framebufferPoint(from: gr.location(in: self)) else { return }
        let translation = gr.translation(in: self)

        // Accumulate translation into integer wheel steps. The threshold
        // (24pt) is chosen to roughly match one "notch" of a physical
        // wheel so scrolling isn't either frantic or stuck.
        let threshold: CGFloat = 24
        let vSteps = UInt32(abs(translation.y) / threshold)
        let hSteps = UInt32(abs(translation.x) / threshold)

        if vSteps > 0 {
            session.sendWheel(translation.y > 0 ? .up : .down, x: fb.x, y: fb.y, steps: vSteps)
        }
        if hSteps > 0 {
            session.sendWheel(translation.x > 0 ? .left : .right, x: fb.x, y: fb.y, steps: hSteps)
        }

        if vSteps > 0 || hSteps > 0 {
            gr.setTranslation(.zero, in: self)
        }
    }

    @objc private func handleLongPress(_ gr: UILongPressGestureRecognizer) {
        guard let session, let fb = framebufferPoint(from: gr.location(in: self)) else { return }
        switch gr.state {
        case .began:
            isLeftButtonHeld = true
            session.sendMouse(button: .left, down: true, x: fb.x, y: fb.y)
            // haptic feedback is done in SwiftUI wrapper
        case .ended, .cancelled, .failed:
            if isLeftButtonHeld {
                session.sendMouse(button: .left, down: false, x: fb.x, y: fb.y)
                isLeftButtonHeld = false
            }
        default: break
        }
    }

    @objc private func handleHover(_ gr: UIHoverGestureRecognizer) {
        guard let session, let fb = framebufferPoint(from: gr.location(in: self)) else { return }
        session.sendPointerMove(x: fb.x, y: fb.y)
    }

    // MARK: - Direct pointer (mouse/trackpad) physical buttons

    public override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        super.pressesBegan(presses, with: event)
    }

    // MARK: - Coordinate mapping

    /// Convert a view-space point to framebuffer pixel coordinates.
    /// Returns nil when the framebuffer is unknown or the point falls in
    /// the letterbox area outside the image.
    private func framebufferPoint(from viewPoint: CGPoint) -> (x: UInt16, y: UInt16)? {
        guard let session else { return nil }
        let fbSize = session.framebufferSize
        guard fbSize.width > 0, fbSize.height > 0, bounds.width > 0, bounds.height > 0 else {
            return nil
        }

        let scale = min(bounds.width / fbSize.width, bounds.height / fbSize.height)
        let scaledW = fbSize.width * scale
        let scaledH = fbSize.height * scale
        let offsetX = (bounds.width - scaledW) * 0.5
        let offsetY = (bounds.height - scaledH) * 0.5

        let localX = (viewPoint.x - offsetX) / scale
        let localY = (viewPoint.y - offsetY) / scale
        guard localX >= 0, localY >= 0, localX < fbSize.width, localY < fbSize.height else {
            return nil
        }
        return (UInt16(clamping: Int(localX.rounded())), UInt16(clamping: Int(localY.rounded())))
    }

    private func clearPointer() {
        isLeftButtonHeld = false
        lastForwardedPoint = nil
    }
}

public struct VNCPointerInputRepresentable: UIViewRepresentable {
    @Environment(VNCSessionController.self) private var session

    public init() {}

    public func makeUIView(context: Context) -> VNCPointerInputView {
        let view = VNCPointerInputView()
        view.session = session
        return view
    }

    public func updateUIView(_ view: VNCPointerInputView, context: Context) {
        view.session = session
    }
}
