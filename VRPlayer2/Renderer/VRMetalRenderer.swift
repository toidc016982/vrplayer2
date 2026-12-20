import CoreVideo
import Foundation
import Metal
import MetalKit
import simd

/// Zero-copy Metal renderer converting NV12/BGRA CVPixelBuffer frames into spherical/VR dual-eye output.
final class VRMetalRenderer: NSObject, MTKViewDelegate {
    private let device: MTLDevice
    private let commandQueue: MTLCommandQueue
    private let pipelineState: MTLRenderPipelineState
    private var textureCache: CVMetalTextureCache?
    private let fallbackYTexture: MTLTexture
    private let fallbackChromaTexture: MTLTexture

    private let motionTracker: MotionTracker
    private weak var videoEngine: (any VRVideoEngineProtocol)?

    var isStereo: Bool = false
    var opticalSettings: VROpticalSettings = VROpticalSettings()

    private var lastYCVTex: CVMetalTexture?
    private var lastChromaCVTex: CVMetalTexture?
    private var lastYTexture: MTLTexture?
    private var lastChromaTexture: MTLTexture?
    private var lastIsNV12: Bool = false
    private var lastIsFullRange: Bool = false

    init?(mtkView: MTKView, motionTracker: MotionTracker, videoEngine: any VRVideoEngineProtocol) {
        guard let device = mtkView.device ?? MTLCreateSystemDefaultDevice(),
              let commandQueue = device.makeCommandQueue(),
              let library = device.makeDefaultLibrary(),
              let vertFn = library.makeFunction(name: "vrVertexShader"),
              let fragFn = library.makeFunction(name: "vrFragmentShader") else {
            return nil
        }

        let desc = MTLRenderPipelineDescriptor()
        desc.vertexFunction = vertFn
        desc.fragmentFunction = fragFn
        desc.colorAttachments[0].pixelFormat = mtkView.colorPixelFormat

        guard let pipeline = try? device.makeRenderPipelineState(descriptor: desc) else {
            return nil
        }

        let yDesc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm,
            width: 1,
            height: 1,
            mipmapped: false
        )
        yDesc.usage = [.shaderRead]
        guard let fallbackY = device.makeTexture(descriptor: yDesc) else {
            return nil
        }
        var blackPixel: [UInt8] = [0, 0, 0, 255]
        fallbackY.replace(
            region: MTLRegionMake2D(0, 0, 1, 1),
            mipmapLevel: 0,
            withBytes: &blackPixel,
            bytesPerRow: 4
        )

        let cDesc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rg8Unorm,
            width: 1,
            height: 1,
            mipmapped: false
        )
        cDesc.usage = [.shaderRead]
        guard let fallbackChroma = device.makeTexture(descriptor: cDesc) else {
            return nil
        }
        var neutralChroma: [UInt8] = [128, 128]
        fallbackChroma.replace(
            region: MTLRegionMake2D(0, 0, 1, 1),
            mipmapLevel: 0,
            withBytes: &neutralChroma,
            bytesPerRow: 2
        )

        self.device = device
        self.commandQueue = commandQueue
        self.pipelineState = pipeline
        self.fallbackYTexture = fallbackY
        self.fallbackChromaTexture = fallbackChroma
        self.motionTracker = motionTracker
        self.videoEngine = videoEngine

        super.init()

        var cache: CVMetalTextureCache?
        CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, device, nil, &cache)
        self.textureCache = cache
    }

    func resetFrameCache() {
        lastYCVTex = nil
        lastChromaCVTex = nil
        lastYTexture = nil
        lastChromaTexture = nil
        lastIsNV12 = false
        lastIsFullRange = false
        if let cache = textureCache {
            CVMetalTextureCacheFlush(cache, 0)
        }
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
        if let orientation = view.window?.windowScene?.interfaceOrientation,
           orientation != .unknown {
            motionTracker.currentOrientation = orientation
        }
    }

    func draw(in view: MTKView) {
        if let orientation = view.window?.windowScene?.interfaceOrientation,
           orientation != .unknown {
            motionTracker.currentOrientation = orientation
        }

        guard let drawable = view.currentDrawable,
              let renderPass = view.currentRenderPassDescriptor,
              let commandBuffer = commandQueue.makeCommandBuffer(),
              let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: renderPass) else {
            return
        }

        let hasActiveVideo = videoEngine?.hasVideo ?? false
        if !hasActiveVideo {
            lastYCVTex = nil
            lastChromaCVTex = nil
            lastYTexture = nil
            lastChromaTexture = nil
            lastIsNV12 = false
            lastIsFullRange = false
        } else if let pixelBuffer = videoEngine?.copyCurrentPixelBuffer(), let cache = textureCache {
            let fmt = CVPixelBufferGetPixelFormatType(pixelBuffer)
            if fmt == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange ||
               fmt == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange {
                let yW = CVPixelBufferGetWidthOfPlane(pixelBuffer, 0)
                let yH = CVPixelBufferGetHeightOfPlane(pixelBuffer, 0)
                let cW = CVPixelBufferGetWidthOfPlane(pixelBuffer, 1)
                let cH = CVPixelBufferGetHeightOfPlane(pixelBuffer, 1)

                var yCV: CVMetalTexture?
                var cCV: CVMetalTexture?
                let s0 = CVMetalTextureCacheCreateTextureFromImage(
                    kCFAllocatorDefault, cache, pixelBuffer, nil, .r8Unorm, yW, yH, 0, &yCV
                )
                let s1 = CVMetalTextureCacheCreateTextureFromImage(
                    kCFAllocatorDefault, cache, pixelBuffer, nil, .rg8Unorm, cW, cH, 1, &cCV
                )
                if s0 == kCVReturnSuccess, s1 == kCVReturnSuccess,
                   let yCV, let cCV,
                   let yTex = CVMetalTextureGetTexture(yCV),
                   let cTex = CVMetalTextureGetTexture(cCV) {
                    lastYCVTex = yCV
                    lastChromaCVTex = cCV
                    lastYTexture = yTex
                    lastChromaTexture = cTex
                    lastIsNV12 = true
                    lastIsFullRange = (fmt == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange)
                }
            } else {
                let width = CVPixelBufferGetWidth(pixelBuffer)
                let height = CVPixelBufferGetHeight(pixelBuffer)
                var cvTex: CVMetalTexture?
                let status = CVMetalTextureCacheCreateTextureFromImage(
                    kCFAllocatorDefault, cache, pixelBuffer, nil, .bgra8Unorm, width, height, 0, &cvTex
                )
                if status == kCVReturnSuccess, let cvTex, let tex = CVMetalTextureGetTexture(cvTex) {
                    lastYCVTex = cvTex
                    lastChromaCVTex = nil
                    lastYTexture = tex
                    lastChromaTexture = nil
                    lastIsNV12 = false
                    lastIsFullRange = false
                }
            }
            CVMetalTextureCacheFlush(cache, 0)
        }

        let activeYTex = (hasActiveVideo ? lastYTexture : nil) ?? fallbackYTexture
        let activeChromaTex = (hasActiveVideo && lastIsNV12 ? lastChromaTexture : nil) ?? fallbackChromaTexture
        let hasFrame = hasActiveVideo && (lastYTexture != nil)

        var uniforms = VRUniforms(
            rotMatrix: motionTracker.currentRotationMatrix(),
            resolution: simd_float2(Float(max(1.0, view.drawableSize.width)), Float(max(1.0, view.drawableSize.height))),
            fovRadians: opticalSettings.fovDegrees * (.pi / 180.0),
            distortionK1: opticalSettings.distortionK1,
            distortionK2: opticalSettings.distortionK2,
            ipdShift: opticalSettings.ipdShift,
            verticalOffset: opticalSettings.verticalOffset,
            eyeScale: opticalSettings.eyeScale,
            vignetteStrength: opticalSettings.vignetteStrength,
            isStereo: isStereo ? 1 : 0,
            projectionMode: opticalSettings.projection.rawValue,
            swapEyes: opticalSettings.swapEyes ? 1 : 0,
            hasVideo: hasFrame ? 1 : 0,
            showCenterLine: opticalSettings.showCenterLine ? 1 : 0,
            isNV12: (hasFrame && lastIsNV12) ? 1 : 0,
            isFullRange: (hasFrame && lastIsFullRange) ? 1 : 0
        )

        encoder.setRenderPipelineState(pipelineState)
        encoder.setFragmentBytes(&uniforms, length: MemoryLayout<VRUniforms>.stride, index: 0)
        encoder.setFragmentTexture(activeYTex, index: 0)
        encoder.setFragmentTexture(activeChromaTex, index: 1)
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        encoder.endEncoding()

        commandBuffer.present(drawable)
        commandBuffer.commit()
    }
}
