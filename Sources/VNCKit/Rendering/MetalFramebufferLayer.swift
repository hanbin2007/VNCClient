import Foundation
import UIKit
import Metal
import MetalKit
import CoreImage

/// Metal-backed UIView that renders the VNC framebuffer.
///
/// Sits at framebuffer-native pixel size inside the zoomable content
/// container — any visual scaling is handled by the enclosing
/// `UIScrollView.zoomScale`, so the GPU pipeline always works on 1:1
/// pixels and the scroll view's crisp bitmap zoom does the resampling.
///
/// Pulls latest CGImage via the session controller's frameTick. `isPaused`
/// + `enableSetNeedsDisplay` keep idle frames free.
@MainActor
public final class MetalFramebufferLayer: MTKView {
    private var ciContext: CIContext?
    private var cmdQueue: MTLCommandQueue?
    private var lastTickDrawn: UInt64 = .max

    public weak var session: VNCSessionController?

    public init() {
        let device = MTLCreateSystemDefaultDevice() ?? {
            preconditionFailure("Metal is required on this device")
        }()
        super.init(frame: .zero, device: device)
        framebufferOnly = false
        isPaused = true
        enableSetNeedsDisplay = true
        colorPixelFormat = .bgra8Unorm
        clearColor = MTLClearColor(red: 0.04, green: 0.04, blue: 0.05, alpha: 1.0)
        isOpaque = true
        layer.magnificationFilter = .nearest // crisp pixels when zoomed past 1x
        cmdQueue = device.makeCommandQueue()
        ciContext = CIContext(mtlDevice: device, options: [
            .cacheIntermediates: false,
            .allowLowPower: true
        ])
        delegate = self
    }

    required init(coder: NSCoder) { fatalError("init(coder:) not supported") }

    /// External tick — called from SwiftUI `updateUIView` when frameTick
    /// advances. Cheaper than observation because we're inside UIKit.
    public func markFrameDirty() {
        setNeedsDisplay()
    }
}

extension MetalFramebufferLayer: MTKViewDelegate {
    public nonisolated func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    public nonisolated func draw(in view: MTKView) {
        MainActor.assumeIsolated { self.drawOnMain() }
    }

    private func drawOnMain() {
        guard let drawable = currentDrawable,
              let cmdQueue,
              let ciContext,
              let session,
              let cgImage = session.latestFrame else { return }

        let tick = session.frameTick
        if tick == lastTickDrawn { return }
        lastTickDrawn = tick

        let ciImage = CIImage(cgImage: cgImage)
        let drawableSize = drawable.layer.drawableSize
        guard drawableSize.width > 0, drawableSize.height > 0 else { return }

        // The content view is sized to framebuffer.width × framebuffer.height
        // at 1:1, so we blit full-bleed; scroll-view zoomScale handles
        // visual scaling downstream.
        let scaleX = drawableSize.width / ciImage.extent.width
        let scaleY = drawableSize.height / ciImage.extent.height
        let transformed = ciImage.transformed(by: CGAffineTransform(scaleX: scaleX, y: scaleY))

        guard let cmdBuffer = cmdQueue.makeCommandBuffer() else { return }
        ciContext.render(
            transformed,
            to: drawable.texture,
            commandBuffer: cmdBuffer,
            bounds: CGRect(origin: .zero, size: drawableSize),
            colorSpace: CGColorSpaceCreateDeviceRGB()
        )
        cmdBuffer.present(drawable)
        cmdBuffer.commit()
    }
}
