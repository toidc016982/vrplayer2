import Foundation
import simd

/// Uniform buffer shared between Swift and VRShaders.metal (stride = 144 bytes).
struct VRUniforms {
    var rotMatrix: simd_float3x3      // 48 bytes (3 x simd_float3, 16-byte aligned columns)
    var resolution: simd_float2       // 8 bytes
    var texelSize: simd_float2        // 8 bytes
    var tanHalfFov: Float             // 4 bytes
    var distortionK1: Float           // 4 bytes
    var distortionK2: Float           // 4 bytes
    var ipdShift: Float               // 4 bytes
    var verticalOffset: Float         // 4 bytes
    var eyeScale: Float               // 4 bytes
    var vignetteStrength: Float       // 4 bytes
    var stereoConvergence: Float      // 4 bytes
    var sharpness: Float              // 4 bytes
    var contrast: Float               // 4 bytes
    var saturation: Float             // 4 bytes
    var brightness: Float             // 4 bytes
    var isStereo: Int32               // 4 bytes
    var projectionMode: Int32         // 4 bytes
    var swapEyes: Int32               // 4 bytes
    var hasVideo: Int32               // 4 bytes
    var showCenterLine: Int32         // 4 bytes
    var pixelFormatMode: Int32        // 4 bytes (0=BGRA, 1=NV12, 2=YUV420P)
    var isFullRange: Int32            // 4 bytes
    var colorMatrixMode: Int32        // 4 bytes (0=BT.709, 1=BT.601, 2=BT.2020)
}
