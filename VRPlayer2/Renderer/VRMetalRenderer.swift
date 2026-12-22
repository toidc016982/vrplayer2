import CoreVideo
import Foundation
import Metal
import MetalKit
import QuartzCore
import simd

/// Zero-copy Metal renderer converting NV12 / YUV420P / BGRA CVPixelBuffer frames into spherical/VR output.
final class VRMetalRenderer: NSObject, MTKViewDelegate {
    private let device: MTLDevice
    private let commandQueue: MTLCommandQueue
    private let pipelineState: MTLRenderPipelineState
    private var textureCache: CVMetalTextureCache?
    private let fallbackYTexture: MTLTexture
    private let fallbackChromaTexture: MTLTexture
    private let fallbackVTexture: MTLTexture

    private let motionTracker: MotionTracker
    private weak var videoEngine: (any VRVideoEngineProtocol)?

    var isStereo: Bool = false
    var opticalSettings: VROpticalSettings = VROpticalSettings()
    var onVideoFPSUpdate: ((Int) -> Void)?
    var onAutoDetectedProjection: ((VRProjectionMode) -> Void)?

    private var lastYCVTex: CVMetalTexture?
    private var lastChromaCVTex: CVMetalTexture?
    private var lastVCVTex: CVMetalTexture?
    private var lastYTexture: MTLTexture?
    private var lastChromaTexture: MTLTexture?
    private var lastVTexture: MTLTexture?
    private var lastPixelFormatMode: Int32 = 0
    private var lastIsFullRange: Bool = false
    private var lastColorMatrixMode: Int32 = 0
    private var lastTexWidth: Int = 0
    private var lastTexHeight: Int = 0

    private var autoDetectPending: Bool = false
    private var autoDetectAttempts: Int = 0

    private var fpsFrameCount: Int = 0
    private var fpsWindowStart: CFTimeInterval = CACurrentMediaTime()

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

        let vDesc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .r8Unorm,
            width: 1,
            height: 1,
            mipmapped: false
        )
        vDesc.usage = [.shaderRead]
        guard let fallbackV = device.makeTexture(descriptor: vDesc) else {
            return nil
        }
        var neutralV: [UInt8] = [128]
        fallbackV.replace(
            region: MTLRegionMake2D(0, 0, 1, 1),
            mipmapLevel: 0,
            withBytes: &neutralV,
            bytesPerRow: 1
        )

        self.device = device
        self.commandQueue = commandQueue
        self.pipelineState = pipeline
        self.fallbackYTexture = fallbackY
        self.fallbackChromaTexture = fallbackChroma
        self.fallbackVTexture = fallbackV
        self.motionTracker = motionTracker
        self.videoEngine = videoEngine

        super.init()

        var cache: CVMetalTextureCache?
        CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, device, nil, &cache)
        self.textureCache = cache
    }

    func armAutoStereoDetection() {
        autoDetectPending = true
        autoDetectAttempts = 0
    }

    func resetFrameCache() {
        lastYCVTex = nil
        lastChromaCVTex = nil
        lastVCVTex = nil
        lastYTexture = nil
        lastChromaTexture = nil
        lastVTexture = nil
        lastPixelFormatMode = 0
        lastIsFullRange = false
        lastColorMatrixMode = 0
        lastTexWidth = 0
        lastTexHeight = 0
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

    private func detectColorMatrixMode(from pixelBuffer: CVPixelBuffer) -> Int32 {
        if let attachment = CVBufferCopyAttachment(pixelBuffer, kCVImageBufferYCbCrMatrixKey, nil) {
            let cfStr = attachment as CFTypeRef
            if CFGetTypeID(cfStr) == CFStringGetTypeID(),
               CFEqual(cfStr, kCVImageBufferYCbCrMatrix_ITU_R_601_4) {
                return 1
            }
        }
        return 0
    }

    func draw(in view: MTKView) {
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
            lastVCVTex = nil
            lastYTexture = nil
            lastChromaTexture = nil
            lastVTexture = nil
            lastPixelFormatMode = 0
            lastIsFullRange = false
            lastColorMatrixMode = 0
            lastTexWidth = 0
            lastTexHeight = 0
        } else if let pixelBuffer = videoEngine?.copyCurrentPixelBuffer(), let cache = textureCache {
            fpsFrameCount += 1
            let now = CACurrentMediaTime()
            if now - fpsWindowStart >= 1.0 {
                let measured = Int(round(Double(fpsFrameCount) / (now - fpsWindowStart)))
                fpsFrameCount = 0
                fpsWindowStart = now
                if let onVideoFPSUpdate {
                    DispatchQueue.main.async { onVideoFPSUpdate(measured) }
                }
            }

            if autoDetectPending {
                autoDetectAttempts += 1
                if let detected = AutoStereoDetector.detect(from: pixelBuffer) {
                    autoDetectPending = false
                    DispatchQueue.main.async { [weak self] in
                        self?.onAutoDetectedProjection?(detected)
                    }
                } else if autoDetectAttempts >= 30 {
                    autoDetectPending = false
                }
            }

            lastTexWidth = CVPixelBufferGetWidth(pixelBuffer)
            lastTexHeight = CVPixelBufferGetHeight(pixelBuffer)
            lastColorMatrixMode = detectColorMatrixMode(from: pixelBuffer)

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
                    lastVCVTex = nil
                    lastYTexture = yTex
                    lastChromaTexture = cTex
                    lastVTexture = nil
                    lastPixelFormatMode = 1
                    lastIsFullRange = (fmt == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange)
                }
            } else if fmt == kCVPixelFormatType_420YpCbCr8Planar ||
                      fmt == kCVPixelFormatType_420YpCbCr8PlanarFullRange {
                let yW = CVPixelBufferGetWidthOfPlane(pixelBuffer, 0)
                let yH = CVPixelBufferGetHeightOfPlane(pixelBuffer, 0)
                let uW = CVPixelBufferGetWidthOfPlane(pixelBuffer, 1)
                let uH = CVPixelBufferGetHeightOfPlane(pixelBuffer, 1)
                let vW = CVPixelBufferGetWidthOfPlane(pixelBuffer, 2)
                let vH = CVPixelBufferGetHeightOfPlane(pixelBuffer, 2)

                var yCV: CVMetalTexture?
                var uCV: CVMetalTexture?
                var vCV: CVMetalTexture?
                let s0 = CVMetalTextureCacheCreateTextureFromImage(
                    kCFAllocatorDefault, cache, pixelBuffer, nil, .r8Unorm, yW, yH, 0, &yCV
                )
                let s1 = CVMetalTextureCacheCreateTextureFromImage(
                    kCFAllocatorDefault, cache, pixelBuffer, nil, .r8Unorm, uW, uH, 1, &uCV
                )
                let s2 = CVMetalTextureCacheCreateTextureFromImage(
                    kCFAllocatorDefault, cache, pixelBuffer, nil, .r8Unorm, vW, vH, 2, &vCV
                )
                if s0 == kCVReturnSuccess, s1 == kCVReturnSuccess, s2 == kCVReturnSuccess,
                   let yCV, let uCV, let vCV,
                   let yTex = CVMetalTextureGetTexture(yCV),
                   let uTex = CVMetalTextureGetTexture(uCV),
                   let vTex = CVMetalTextureGetTexture(vCV) {
                    lastYCVTex = yCV
                    lastChromaCVTex = uCV
                    lastVCVTex = vCV
                    lastYTexture = yTex
                    lastChromaTexture = uTex
                    lastVTexture = vTex
                    lastPixelFormatMode = 2
                    lastIsFullRange = (fmt == kCVPixelFormatType_420YpCbCr8PlanarFullRange)
                }
            } else {
                var cvTex: CVMetalTexture?
                let status = CVMetalTextureCacheCreateTextureFromImage(
                    kCFAllocatorDefault, cache, pixelBuffer, nil, .bgra8Unorm, lastTexWidth, lastTexHeight, 0, &cvTex
                )
                if status == kCVReturnSuccess, let cvTex, let tex = CVMetalTextureGetTexture(cvTex) {
                    lastYCVTex = cvTex
                    lastChromaCVTex = nil
                    lastVCVTex = nil
                    lastYTexture = tex
                    lastChromaTexture = nil
                    lastVTexture = nil
                    lastPixelFormatMode = 0
                    lastIsFullRange = false
                }
            }
            CVMetalTextureCacheFlush(cache, 0)
        }

        let activeYTex = (hasActiveVideo ? lastYTexture : nil) ?? fallbackYTexture
        let activeChromaTex = (hasActiveVideo && lastPixelFormatMode != 0 ? lastChromaTexture : nil) ?? fallbackChromaTexture
        let activeVTex = (hasActiveVideo && lastPixelFormatMode == 2 ? lastVTexture : nil) ?? fallbackVTexture
        let hasFrame = hasActiveVideo && (lastYTexture != nil)
        let tanHalfFov = tan(opticalSettings.fovDegrees * (.pi / 180.0) * 0.5)
        let texel = (lastTexWidth > 0 && lastTexHeight > 0)
            ? simd_float2(1.0 / Float(lastTexWidth), 1.0 / Float(lastTexHeight))
            : simd_float2(0, 0)

        var uniforms = VRUniforms(
            rotMatrix: motionTracker.currentRotationMatrix(),
            resolution: simd_float2(Float(max(1.0, view.drawableSize.width)), Float(max(1.0, view.drawableSize.height))),
            texelSize: texel,
            tanHalfFov: tanHalfFov,
            distortionK1: opticalSettings.distortionK1,
            distortionK2: opticalSettings.distortionK2,
            ipdShift: opticalSettings.ipdShift,
            verticalOffset: opticalSettings.verticalOffset,
            eyeScale: opticalSettings.eyeScale,
            vignetteStrength: opticalSettings.vignetteStrength,
            stereoConvergence: opticalSettings.stereoConvergence,
            sharpness: opticalSettings.sharpness,
            contrast: opticalSettings.contrast,
            saturation: opticalSettings.saturation,
            brightness: opticalSettings.brightness,
            isStereo: isStereo ? 1 : 0,
            projectionMode: opticalSettings.projection.rawValue,
            swapEyes: opticalSettings.swapEyes ? 1 : 0,
            hasVideo: hasFrame ? 1 : 0,
            showCenterLine: opticalSettings.showCenterLine ? 1 : 0,
            pixelFormatMode: hasFrame ? lastPixelFormatMode : 0,
            isFullRange: (hasFrame && lastIsFullRange) ? 1 : 0,
            colorMatrixMode: hasFrame ? lastColorMatrixMode : 0
        )

        encoder.setRenderPipelineState(pipelineState)
        encoder.setFragmentBytes(&uniforms, length: MemoryLayout<VRUniforms>.stride, index: 0)
        encoder.setFragmentTexture(activeYTex, index: 0)
        encoder.setFragmentTexture(activeChromaTex, index: 1)
        encoder.setFragmentTexture(activeVTex, index: 2)
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        encoder.endEncoding()

        commandBuffer.present(drawable)
        commandBuffer.commit()
    }
}
