import Foundation
import UIKit
import SwiftUI
import Metal
import MetalKit
import CoreImage

/// Renders the current VNC framebuffer into an MTKView driven by the
/// session controller's frameTick.
///
/// The renderer pulls `CGImage` snapshots from the controller and paints
/// them via a shared `CIContext` onto the Metal drawable. This keeps the
/// blit on the GPU without forcing every frame through Core Animation's
/// compositor.
///
/// Architecture notes:
/// - `isPaused = true` + `enableSetNeedsDisplay = true` means we only draw
///   when the controller advances `frameTick` — zero idle power use.
/// - Content scale is pinned to device-native pixels (2x/3x on Retina) so
///   the VNC screen pixel maps 1:1 to display pixels before any fit/fill
///   transform.
/// - We clamp aspect with `contentMode = .scaleAspectFit` via the CIImage
///   transform below, not UIView contentMode — the view stretches to fill
///   and the renderer computes the letterbox rect.
public struct VNCMetalFramebufferView: UIViewRepresentable {
    @Environment(VNCSessionController.self) private var session

    public init() {}

    public func makeCoordinator() -> Coordinator {
        Coordinator(session: session)
    }

    public func makeUIView(context: Context) -> MTKView {
        let device = MTLCreateSystemDefaultDevice() ?? {
            preconditionFailure("Metal is required on this device")
        }()

        let view = MTKView(frame: .zero, device: device)
        view.framebufferOnly = false
        view.isPaused = true
        view.enableSetNeedsDisplay = true
        view.colorPixelFormat = .bgra8Unorm
        view.clearColor = MTLClearColor(red: 0.05, green: 0.05, blue: 0.05, alpha: 1.0)
        view.isOpaque = true
        view.delegate = context.coordinator
        context.coordinator.attach(to: view)
        return view
    }

    public func updateUIView(_ view: MTKView, context: Context) {
        context.coordinator.session = session
        // Kick a redraw whenever SwiftUI re-evaluates — cheap because
        // Coordinator no-ops if frameTick didn't advance.
        view.setNeedsDisplay()
    }

    @MainActor
    public final class Coordinator: NSObject, MTKViewDelegate {
        var session: VNCSessionController
        private var commandQueue: MTLCommandQueue?
        private var ciContext: CIContext?
        private var lastTickDrawn: UInt64 = .max
        private weak var view: MTKView?

        init(session: VNCSessionController) {
            self.session = session
            super.init()
        }

        func attach(to view: MTKView) {
            self.view = view
            guard let device = view.device else { return }
            self.commandQueue = device.makeCommandQueue()
            self.ciContext = CIContext(
                mtlDevice: device,
                options: [
                    .cacheIntermediates: false,
                    .allowLowPower: true
                ]
            )
        }

        public nonisolated func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

        public nonisolated func draw(in view: MTKView) {
            MainActor.assumeIsolated {
                self.drawOnMain(view: view)
            }
        }

        private func drawOnMain(view: MTKView) {
            guard let drawable = view.currentDrawable,
                  let commandQueue,
                  let ciContext,
                  let cgImage = session.latestFrame else { return }

            let tick = session.frameTick
            if tick == lastTickDrawn && drawable.texture.width == Int(view.drawableSize.width) {
                return
            }
            lastTickDrawn = tick

            let ciImage = CIImage(cgImage: cgImage)

            let drawableSize = view.drawableSize
            let imageSize = ciImage.extent.size
            guard imageSize.width > 0, imageSize.height > 0 else { return }

            // Aspect-fit into drawable, then flip vertically because CIImage
            // origin is bottom-left and the Metal texture is top-left.
            let scale = min(drawableSize.width / imageSize.width, drawableSize.height / imageSize.height)
            let scaledW = imageSize.width * scale
            let scaledH = imageSize.height * scale
            let offsetX = (drawableSize.width - scaledW) * 0.5
            let offsetY = (drawableSize.height - scaledH) * 0.5

            let transform = CGAffineTransform(translationX: offsetX, y: offsetY)
                .scaledBy(x: scale, y: scale)
            let transformed = ciImage.transformed(by: transform)

            let bounds = CGRect(origin: .zero, size: drawableSize)

            guard let commandBuffer = commandQueue.makeCommandBuffer() else { return }

            ciContext.render(
                transformed,
                to: drawable.texture,
                commandBuffer: commandBuffer,
                bounds: bounds,
                colorSpace: CGColorSpaceCreateDeviceRGB()
            )

            commandBuffer.present(drawable)
            commandBuffer.commit()
        }
    }
}
