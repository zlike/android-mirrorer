import CoreVideo
import MetalKit

public enum VideoColorMatrix {
    case bt601
    case bt709
}

@MainActor
public final class MetalVideoRenderer: NSObject, MTKViewDelegate {
    public let view: MTKView
    public private(set) var submittedFrameCount: UInt64 = 0
    public private(set) var renderedFrameCount: UInt64 = 0

    private let queue: MTLCommandQueue
    private let pipeline: MTLRenderPipelineState
    private let cache: CVMetalTextureCache
    private let onError: (Error) -> Void
    private let untaggedColorMatrix: VideoColorMatrix?
    private var frame: DecodedVideoFrame?

    private struct Uniforms {
        var scale: SIMD2<Float>
        var padding = SIMD2<Float>(repeating: 0)
        var red: SIMD4<Float>
        var green: SIMD4<Float>
        var blue: SIMD4<Float>
    }

    // These immutable references only extend GPU resource lifetime across the completion callback.
    private final class InFlightResources: @unchecked Sendable {
        let frame: DecodedVideoFrame
        let y: CVMetalTexture
        let uv: CVMetalTexture

        init(frame: DecodedVideoFrame, y: CVMetalTexture, uv: CVMetalTexture) {
            self.frame = frame
            self.y = y
            self.uv = uv
        }
    }

    public init(untaggedColorMatrix: VideoColorMatrix? = nil, onError: @escaping (Error) -> Void) throws {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else {
            throw MediaPipelineError.unavailable("Metal device/command queue")
        }
        guard let url = Bundle.module.url(forResource: "Shaders", withExtension: "metal") else {
            throw MediaPipelineError.unavailable("Metal shader resource")
        }
        let library = try device.makeLibrary(source: String(contentsOf: url), options: nil)
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = library.makeFunction(name: "videoVertex")
        descriptor.fragmentFunction = library.makeFunction(name: "videoFragment")
        descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
        pipeline = try device.makeRenderPipelineState(descriptor: descriptor)
        var textureCache: CVMetalTextureCache?
        let status = CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, device, nil, &textureCache)
        guard status == kCVReturnSuccess, let textureCache else {
            throw MediaPipelineError.operationFailed("create Metal texture cache", status)
        }
        self.cache = textureCache
        self.queue = queue
        self.onError = onError
        self.untaggedColorMatrix = untaggedColorMatrix
        view = MTKView(frame: .zero, device: device)
        super.init()
        view.colorPixelFormat = .bgra8Unorm
        view.framebufferOnly = true
        view.clearColor = MTLClearColorMake(0, 0, 0, 1)
        view.isPaused = true
        // Coalesce submits into AppKit's display cycle; a synchronous draw per frame blocked the
        // main actor in nextDrawable for about one refresh interval.
        view.enableSetNeedsDisplay = true
        view.autoResizeDrawable = true
        view.delegate = self
    }

    /// Submit on the main actor. Only the newest submitted frame is drawn on the next display
    /// cycle; frames superseded before then are dropped. No timer/display link or idle redraw is installed.
    public func submit(_ frame: DecodedVideoFrame) throws {
        let buffer = frame.pixelBuffer
        let format = CVPixelBufferGetPixelFormatType(buffer)
        guard format == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
                || format == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
              CVPixelBufferGetPlaneCount(buffer) == 2,
              CVPixelBufferGetIOSurface(buffer) != nil else {
            throw MediaPipelineError.unsupported("renderer requires IOSurface-backed 8-bit NV12")
        }
        // Validate color metadata before accepting the frame, including when the view is hidden.
        _ = try colorRows(buffer)
        self.frame = frame
        submittedFrameCount += 1
        view.needsDisplay = true
    }

    /// Releases the retained image without a redraw; hide the mirroring view on teardown.
    public func clear() {
        frame = nil
        CVMetalTextureCacheFlush(cache, 0)
    }

    public func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    public func draw(in view: MTKView) {
        guard let frame else { return }
        // A minimized/hidden view can legitimately have no drawable; retain the latest frame.
        guard let pass = view.currentRenderPassDescriptor, let drawable = view.currentDrawable else { return }
        do {
            let pixelBuffer = frame.pixelBuffer
            let y = try texture(pixelBuffer, plane: 0, format: .r8Unorm)
            let uv = try texture(pixelBuffer, plane: 1, format: .rg8Unorm)
            guard let yTexture = CVMetalTextureGetTexture(y), let uvTexture = CVMetalTextureGetTexture(uv),
                  let command = queue.makeCommandBuffer(),
                  let encoder = command.makeRenderCommandEncoder(descriptor: pass) else {
                throw MediaPipelineError.unavailable("Metal render command/textures")
            }
            let videoAspect = Float(CVPixelBufferGetWidth(pixelBuffer)) / Float(CVPixelBufferGetHeight(pixelBuffer))
            let viewAspect = Float(view.drawableSize.width / view.drawableSize.height)
            let scale = videoAspect > viewAspect
                ? SIMD2<Float>(1, viewAspect / videoAspect)
                : SIMD2<Float>(videoAspect / viewAspect, 1)
            let rows = try colorRows(pixelBuffer)
            var uniforms = Uniforms(scale: scale, red: rows.0, green: rows.1, blue: rows.2)
            encoder.setRenderPipelineState(pipeline)
            encoder.setVertexBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 0)
            encoder.setFragmentBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 0)
            encoder.setFragmentTexture(yTexture, index: 0)
            encoder.setFragmentTexture(uvTexture, index: 1)
            encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
            encoder.endEncoding()
            command.present(drawable)
            let reportError = onError
            let resources = InFlightResources(frame: frame, y: y, uv: uv)
            command.addCompletedHandler { command in
                // Keep the CVMetalTexture wrappers and IOSurface alive until the GPU is done.
                withExtendedLifetime(resources) {}
                if let error = command.error {
                    Task { @MainActor in reportError(error) }
                }
            }
            command.commit()
            renderedFrameCount += 1
        } catch {
            onError(error)
        }
    }

    private func texture(_ buffer: CVPixelBuffer, plane: Int, format: MTLPixelFormat) throws -> CVMetalTexture {
        var texture: CVMetalTexture?
        let status = CVMetalTextureCacheCreateTextureFromImage(
            kCFAllocatorDefault, cache, buffer, nil, format,
            CVPixelBufferGetWidthOfPlane(buffer, plane), CVPixelBufferGetHeightOfPlane(buffer, plane),
            plane, &texture)
        guard status == kCVReturnSuccess, let texture else {
            throw MediaPipelineError.operationFailed("bind NV12 plane \(plane)", status)
        }
        return texture
    }

    private func colorRows(_ buffer: CVPixelBuffer) throws -> (SIMD4<Float>, SIMD4<Float>, SIMD4<Float>) {
        let matrix = CVBufferCopyAttachment(buffer, kCVImageBufferYCbCrMatrixKey, nil)
        let selectedMatrix: VideoColorMatrix
        if let matrix {
            if CFEqual(matrix, kCVImageBufferYCbCrMatrix_ITU_R_709_2) {
                selectedMatrix = .bt709
            } else if CFEqual(matrix, kCVImageBufferYCbCrMatrix_ITU_R_601_4) {
                selectedMatrix = .bt601
            } else {
                throw MediaPipelineError.unsupported("YCbCr color matrix \(matrix); negotiate SDR BT.709/BT.601")
            }
        } else {
            guard let untaggedColorMatrix else {
                throw MediaPipelineError.unsupported("untagged YCbCr frame requires an explicit stream color-matrix assumption")
            }
            selectedMatrix = untaggedColorMatrix
        }
        let kr: Float
        let kb: Float
        switch selectedMatrix {
        case .bt709: (kr, kb) = (0.2126, 0.0722)
        case .bt601: (kr, kb) = (0.299, 0.114)
        }
        if let transfer = CVBufferCopyAttachment(buffer, kCVImageBufferTransferFunctionKey, nil),
           CFEqual(transfer, kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ)
            || CFEqual(transfer, kCVImageBufferTransferFunction_ITU_R_2100_HLG) {
            throw MediaPipelineError.unsupported("HDR transfer function; negotiate SDR video")
        }
        let limited = CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        let yScale: Float = limited ? 255 / 219 : 1
        let cScale: Float = limited ? 255 / 224 : 1
        let yOffset: Float = limited ? 16 / 255 : 0
        let cOffset: Float = 128 / 255
        let rCr = 2 * (1 - kr) * cScale
        let bCb = 2 * (1 - kb) * cScale
        let gCb = -2 * kb * (1 - kb) / (1 - kr - kb) * cScale
        let gCr = -2 * kr * (1 - kr) / (1 - kr - kb) * cScale
        return (
            SIMD4(yScale, 0, rCr, -yScale * yOffset - rCr * cOffset),
            SIMD4(yScale, gCb, gCr, -yScale * yOffset - (gCb + gCr) * cOffset),
            SIMD4(yScale, bCb, 0, -yScale * yOffset - bCb * cOffset)
        )
    }
}
