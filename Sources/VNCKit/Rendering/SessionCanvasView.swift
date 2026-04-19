import UIKit
import SwiftUI

/// The full session canvas: a zoomable, pannable scroll view containing
/// the Metal framebuffer + the pointer overlay. This is the single view
/// SwiftUI embeds for the "connected remote screen" experience.
///
/// Layer ordering:
/// ```
/// SessionCanvasUIView                                   (window coord space)
///   └─ UIScrollView                                     (pan + pinch zoom)
///         └─ contentView (size = framebuffer px)        (content / 1:1)
///               ├─ MetalFramebufferLayer                (full-bleed)
///               ├─ PointerOverlayView                   (gestures)
///               └─ PrecisionCursorLayer                 (ghost + connector)
/// ```
///
/// Zoom/pan ergonomics:
/// - Two-finger pan at fit scale → remote mouse-wheel scroll (handled by
///   the overlay's scrollPan). Two-finger pan when zoomed in → canvas
///   pan (handled by the scroll view's native pan). Hand-off is governed
///   by `scrollView.panGestureRecognizer.require(toFail: overlay.scrollPan)`
///   plus the overlay's `shouldBegin` delegate.
/// - Pinch zooms (0.5x–4x). Double-tap toggles between fit and 2x.
/// - One-finger pan is handled by the pointer overlay, not the scroll view.
@MainActor
public final class SessionCanvasUIView: UIView {
    public let scrollView = UIScrollView()
    public let contentView = UIView()
    public let metalView = MetalFramebufferLayer()
    public let pointerOverlay = PointerOverlayView()

    public var session: VNCSessionController? {
        didSet {
            metalView.session = session
            pointerOverlay.session = session
            updateContentSize()
        }
    }
    public var inputMode: PointerOverlayView.InputMode = .touch {
        didSet { pointerOverlay.inputMode = inputMode }
    }

    private var lastAppliedFramebufferSize: CGSize = .zero

    public init() {
        super.init(frame: .zero)
        backgroundColor = .black

        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.backgroundColor = .black
        scrollView.minimumZoomScale = 0.5
        scrollView.maximumZoomScale = 4.0
        scrollView.showsVerticalScrollIndicator = false
        scrollView.showsHorizontalScrollIndicator = false
        scrollView.decelerationRate = .normal
        scrollView.bouncesZoom = true
        scrollView.delegate = self
        scrollView.contentInsetAdjustmentBehavior = .never
        // Two-finger pan scrolls; one-finger is reserved for pointer input.
        scrollView.panGestureRecognizer.minimumNumberOfTouches = 2
        scrollView.panGestureRecognizer.maximumNumberOfTouches = 2
        addSubview(scrollView)

        contentView.backgroundColor = .black
        scrollView.addSubview(contentView)

        metalView.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(metalView)

        pointerOverlay.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(pointerOverlay)
        pointerOverlay.enclosingScrollView = scrollView

        // When fit-zoomed, the overlay's 2-finger scrollPan wins and emits
        // mouse-wheel events; the scroll view has nothing to pan. When
        // zoomed in, the overlay's scrollPan refuses to begin (via its
        // `shouldBegin` delegate), and the scroll view's pan takes over.
        // The require(toFail:) below serializes the two: scroll view
        // starts only after our scrollPan has failed.
        if let overlayScrollPan = pointerOverlay.gestureRecognizers?.first(where: {
            ($0 as? UIPanGestureRecognizer)?.minimumNumberOfTouches == 2
        }) {
            scrollView.panGestureRecognizer.require(toFail: overlayScrollPan)
        }

        NSLayoutConstraint.activate([
            scrollView.topAnchor.constraint(equalTo: topAnchor),
            scrollView.leadingAnchor.constraint(equalTo: leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])

        // Double-tap zoom toggle
        let doubleTap = UITapGestureRecognizer(target: self, action: #selector(handleDoubleTap(_:)))
        doubleTap.numberOfTapsRequired = 2
        scrollView.addGestureRecognizer(doubleTap)
        pointerOverlay.requireDoubleTapToFail(doubleTap)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) not supported") }

    // MARK: - Layout

    public override func layoutSubviews() {
        super.layoutSubviews()
        centerContentInScrollView()
    }

    /// Called by the SwiftUI bridge whenever the session's framebuffer
    /// size or current frame changes.
    public func syncFromSession() {
        guard let session else { return }

        let fbSize = session.framebufferSize
        if fbSize != lastAppliedFramebufferSize, fbSize.width > 0, fbSize.height > 0 {
            lastAppliedFramebufferSize = fbSize
            updateContentSize()
            fitToScreen(animated: false)
        }

        // Forward remote OS cursor into the precision-cursor ghost.
        pointerOverlay.precisionCursor.remoteCursorImage = session.cursorImage

        metalView.markFrameDirty()
    }

    private func updateContentSize() {
        guard let session else { return }
        let fbSize = session.framebufferSize
        guard fbSize.width > 0, fbSize.height > 0 else { return }

        contentView.frame = CGRect(origin: .zero, size: fbSize)
        metalView.frame = contentView.bounds
        pointerOverlay.frame = contentView.bounds
        scrollView.contentSize = fbSize

        pointerOverlay.framebufferSize = fbSize
        pointerOverlay.precisionCursor.zoomScale = scrollView.zoomScale
    }

    /// Pick a zoomScale that fits the framebuffer inside the visible area
    /// with minimum bounds = entire content visible, and set it as the
    /// default "home" scale.
    public func fitToScreen(animated: Bool) {
        guard let session else { return }
        let fbSize = session.framebufferSize
        guard fbSize.width > 0, fbSize.height > 0, bounds.width > 0, bounds.height > 0 else { return }

        let scale = min(bounds.width / fbSize.width, bounds.height / fbSize.height)
        scrollView.minimumZoomScale = scale * 0.5
        scrollView.maximumZoomScale = max(scale * 4, 2.5)
        scrollView.setZoomScale(scale, animated: animated)
    }

    @objc private func handleDoubleTap(_ gr: UITapGestureRecognizer) {
        let fitScale = scrollView.minimumZoomScale * 2 // rough fit
        if abs(scrollView.zoomScale - fitScale) < 0.01 {
            scrollView.setZoomScale(fitScale * 2, animated: true)
        } else {
            fitToScreen(animated: true)
        }
    }

    /// Center content inside scroll view when the zoomed content is
    /// smaller than the viewport — prevents it floating at (0, 0).
    private func centerContentInScrollView() {
        let boundsSize = scrollView.bounds.size
        var frame = contentView.frame
        frame.origin.x = max(0, (boundsSize.width - frame.width) / 2)
        frame.origin.y = max(0, (boundsSize.height - frame.height) / 2)
        contentView.frame = frame
    }
}

extension SessionCanvasUIView: UIScrollViewDelegate {
    public func viewForZooming(in scrollView: UIScrollView) -> UIView? {
        contentView
    }

    public func scrollViewDidZoom(_ scrollView: UIScrollView) {
        pointerOverlay.precisionCursor.zoomScale = scrollView.zoomScale
        centerContentInScrollView()
    }
}

extension PointerOverlayView {
    func requireDoubleTapToFail(_ doubleTap: UITapGestureRecognizer) {
        for recognizer in gestureRecognizers ?? [] where recognizer is UITapGestureRecognizer {
            recognizer.require(toFail: doubleTap)
        }
    }
}

// MARK: - SwiftUI bridge

public struct SessionCanvasRepresentable: UIViewRepresentable {
    @Environment(VNCSessionController.self) private var session
    public let inputMode: PointerOverlayView.InputMode
    /// When true, the hidden soft-keyboard text field owns first responder.
    /// When false, the pointer overlay reclaims it so the UIKit responder
    /// chain delivers hardware key presses to `pressesBegan` / `pressesEnded`.
    public let softKeyboardActive: Bool

    public init(
        inputMode: PointerOverlayView.InputMode = .touch,
        softKeyboardActive: Bool = false
    ) {
        self.inputMode = inputMode
        self.softKeyboardActive = softKeyboardActive
    }

    public func makeUIView(context: Context) -> SessionCanvasUIView {
        let view = SessionCanvasUIView()
        view.session = session
        view.inputMode = inputMode
        return view
    }

    public func updateUIView(_ view: SessionCanvasUIView, context: Context) {
        if view.session !== session {
            view.session = session
        }
        view.inputMode = inputMode
        // Touch the observable properties SwiftUI needs to track so a
        // change in any of them re-runs updateUIView. Without reading
        // `frameTick` here, SwiftUI only re-evaluates on framebufferSize
        // / cursorImage changes — the display freezes after the first
        // frame because subsequent framebuffer updates only bump
        // `frameTick` + `latestFrame` and neither would be observed.
        _ = session.frameTick
        _ = session.latestFrame
        view.syncFromSession()

        // Reclaim hardware-keyboard focus whenever the soft keyboard isn't
        // the active sink. Deferred so we don't race SoftKeyboardSink's own
        // resignFirstResponder call in the same render pass.
        if !softKeyboardActive {
            DispatchQueue.main.async {
                view.pointerOverlay.claimKeyboardFocusIfNeeded()
            }
        }
    }
}
