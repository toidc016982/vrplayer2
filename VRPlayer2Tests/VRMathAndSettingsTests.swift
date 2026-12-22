import CoreVideo
import simd
import UIKit
import XCTest
@testable import VRPlayer2

final class VRMathAndSettingsTests: XCTestCase {

    func testVRUniformsStrideMatchesMetalLayout() {
        // 48 (float3x3) + 16 (2 x float2) + 12*4 (floats) + 8*4 (int32s) = 144 bytes
        XCTAssertEqual(MemoryLayout<VRUniforms>.stride, 144)
    }

    func testRecenterAlignsForwardRayToNegativeZ() {
        let randomRot = simd_quatf(angle: 1.15, axis: simd_normalize(simd_float3(0.2, 0.9, -0.3)))
        for orient in [UIInterfaceOrientation.portrait, .landscapeLeft, .landscapeRight] {
            let yawOff = VRMath.recenterYawOffset(cmQuaternion: randomRot, orientation: orient)
            let camQ = VRMath.cameraQuat(cmQuaternion: randomRot, orientation: orient, yawOffset: yawOff)
            let forward = simd_normalize(camQ.act(simd_float3(0, 0, -1)))

            // Horizontal projection of forward ray should point directly along -Z (x ≈ 0, z < 0).
            XCTAssertEqual(forward.x, 0, accuracy: 1e-4, "Failed for orientation \(orient.rawValue)")
            XCTAssertLessThan(forward.z, 0, "Forward ray should face -Z for orientation \(orient.rawValue)")
        }
    }

    func testManualCameraQuatPitchAndYaw() {
        let identity = VRMath.manualCameraQuat(yaw: 0, pitch: 0)
        let fwd0 = identity.act(simd_float3(0, 0, -1))
        XCTAssertEqual(fwd0.x, 0, accuracy: 1e-5)
        XCTAssertEqual(fwd0.y, 0, accuracy: 1e-5)
        XCTAssertEqual(fwd0.z, -1, accuracy: 1e-5)

        let turnedRight = VRMath.manualCameraQuat(yaw: -.pi / 2, pitch: 0)
        let fwdRight = turnedRight.act(simd_float3(0, 0, -1))
        XCTAssertEqual(fwdRight.x, 1, accuracy: 1e-5)
        XCTAssertEqual(fwdRight.z, 0, accuracy: 1e-5)
    }

    func testProjectionAutoDetectionFromFilename() {
        XCTAssertEqual(VRProjectionMode.detect(fromFilename: "beach_walk_360.mp4"), .mono360)
        XCTAssertEqual(VRProjectionMode.detect(fromFilename: "rollercoaster_3D_SBS.mp4"), .sbs360)
        XCTAssertEqual(VRProjectionMode.detect(fromFilename: "space_tour_360_OU.mov"), .tb360)
        XCTAssertEqual(VRProjectionMode.detect(fromFilename: "concert_VR180_SBS.mp4"), .sbs180)
        XCTAssertEqual(VRProjectionMode.detect(fromFilename: "demo_180_TB.mp4"), .tb180)
        XCTAssertEqual(VRProjectionMode.detect(fromFilename: "clip_180.mp4"), .mono180)
        XCTAssertEqual(VRProjectionMode.detect(fromFilename: "clip_MKX200.mp4"), .fisheye200SBS)
        XCTAssertNil(VRProjectionMode.detect(fromFilename: "vrgroup3.mp4"))
    }

    func testOpticalSettingsClampingAndCodableRoundTrip() throws {
        var extreme = VROpticalSettings(
            projection: .sbs180,
            eyeScale: 5.0,
            ipdShift: -1.0,
            verticalOffset: 2.0,
            distortionK1: -0.5,
            distortionK2: 1.5,
            fovDegrees: 200,
            vignetteStrength: -1,
            touchSensitivity: 10,
            swapEyes: true,
            showCenterLine: false,
            lockLandscapeInVR: false,
            activePresetId: "cardboard2"
        )
        extreme = extreme.clamped()

        XCTAssertEqual(extreme.eyeScale, 1.35, accuracy: 1e-5)
        XCTAssertEqual(extreme.ipdShift, -0.20, accuracy: 1e-5)
        XCTAssertEqual(extreme.verticalOffset, 0.20, accuracy: 1e-5)
        XCTAssertEqual(extreme.distortionK1, 0.00, accuracy: 1e-5)
        XCTAssertEqual(extreme.distortionK2, 0.30, accuracy: 1e-5)
        XCTAssertEqual(extreme.fovDegrees, 120.0, accuracy: 1e-5)
        XCTAssertEqual(extreme.vignetteStrength, 0.00, accuracy: 1e-5)
        XCTAssertEqual(extreme.touchSensitivity, 2.50, accuracy: 1e-5)

        let data = try JSONEncoder().encode(extreme)
        let decoded = try JSONDecoder().decode(VROpticalSettings.self, from: data)
        XCTAssertEqual(decoded, extreme)
    }

    func testAllHeadsetPresetsProduceValidClampedSettings() {
        XCTAssertEqual(VRHeadsetPreset.allPresets.count, 8)
        let base = VROpticalSettings()
        for preset in VRHeadsetPreset.allPresets {
            let applied = preset.apply(to: base)
            XCTAssertEqual(applied, applied.clamped(), "Preset \(preset.id) exceeded valid bounds")
            XCTAssertEqual(applied.activePresetId, preset.id)
        }
    }

    func testRecenterYawAndPitchForLyingDownPose() {
        let tilted = simd_quatf(angle: 0.72, axis: simd_normalize(simd_float3(0.8, 0.3, -0.4)))
        let offsets = VRMath.recenterYawAndPitchOffsets(cmQuaternion: tilted, orientation: .landscapeRight)
        let camQ = VRMath.cameraQuat(
            cmQuaternion: tilted,
            orientation: .landscapeRight,
            yawOffset: offsets.yawOffset,
            pitchOffset: offsets.pitchOffset
        )
        let forward = simd_normalize(camQ.act(simd_float3(0, 0, -1)))
        XCTAssertEqual(forward.x, 0, accuracy: 1e-4)
        XCTAssertEqual(forward.y, 0, accuracy: 1e-4)
        XCTAssertLessThan(forward.z, -0.999)
    }

    func testHybridEnginePrefersFFmpegForNonAppleContainers() {
        XCTAssertTrue(HybridVRVideoEngine.shouldPreferFFmpeg(for: URL(fileURLWithPath: "/tmp/movie.mkv")))
        XCTAssertTrue(HybridVRVideoEngine.shouldPreferFFmpeg(for: URL(fileURLWithPath: "/tmp/movie.avi")))
        XCTAssertTrue(HybridVRVideoEngine.shouldPreferFFmpeg(for: URL(fileURLWithPath: "/tmp/movie.webm")))
        XCTAssertFalse(HybridVRVideoEngine.shouldPreferFFmpeg(for: URL(string: "https://example.com/vr.mp4")!))
    }

    func testVideoHistoryStoreSupportsRemoteHTTPURLs() {
        let suiteName = "vrplayer2_test_\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = VideoHistoryStore(userDefaults: defaults)
        let url = URL(string: "https://example.com/videos/demo_360.mp4")!
        let item = store.recordOpen(url: url, projection: .mono360)

        XCTAssertEqual(item.remoteURLString, url.absoluteString)
        XCTAssertEqual(store.resolveURL(for: item)?.absoluteString, url.absoluteString)
    }

    func testGazeNormalizedDeltaAngleWrapAround() {
        XCTAssertEqual(VRGazeMath.normalizedDeltaAngle(from: 175, to: -175), 10, accuracy: 1e-4)
        XCTAssertEqual(VRGazeMath.normalizedDeltaAngle(from: -175, to: 175), -10, accuracy: 1e-4)
        XCTAssertEqual(VRGazeMath.normalizedDeltaAngle(from: 30, to: 45), 15, accuracy: 1e-4)
    }

    func testOpticalSettingsBackwardCompatibleDecoding() throws {
        let legacyJSON = """
        {
          "projection": 3,
          "eyeScale": 0.9,
          "ipdShift": 0.12,
          "fovDegrees": 85
        }
        """.data(using: .utf8)!
        let decoded = try JSONDecoder().decode(VROpticalSettings.self, from: legacyJSON)
        XCTAssertEqual(decoded.projection, .sbs180)
        XCTAssertEqual(decoded.ipdShift, 0.12, accuracy: 1e-5)
        XCTAssertEqual(decoded.sharpness, 0.45, accuracy: 1e-5)
        XCTAssertEqual(decoded.contrast, 1.06, accuracy: 1e-5)
        XCTAssertTrue(decoded.gazeEnabled)
    }

    func testAutoStereoDetectorSBSAndTBAndMono() {
        func makeTestBuffer(width: Int, height: Int, pixelAt: (Int, Int) -> (UInt8, UInt8, UInt8)) -> CVPixelBuffer {
            var pb: CVPixelBuffer?
            CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA, nil, &pb)
            let buffer = pb!
            CVPixelBufferLockBaseAddress(buffer, [])
            let ptr = CVPixelBufferGetBaseAddress(buffer)!.assumingMemoryBound(to: UInt8.self)
            let bpr = CVPixelBufferGetBytesPerRow(buffer)
            for y in 0..<height {
                for x in 0..<width {
                    let (r, g, b) = pixelAt(x, y)
                    let p = ptr.advanced(by: y * bpr + x * 4)
                    p[0] = b; p[1] = g; p[2] = r; p[3] = 255
                }
            }
            CVPixelBufferUnlockBaseAddress(buffer, [])
            return buffer
        }

        let sbs = makeTestBuffer(width: 128, height: 64) { x, y in
            let lx = x % 64
            let v = UInt8((lx * 3 + y * 2) % 240)
            return (v, v, v)
        }
        XCTAssertEqual(AutoStereoDetector.detect(from: sbs), .sbs180)

        let tb = makeTestBuffer(width: 128, height: 64) { x, y in
            let ly = y % 32
            let v = UInt8((x * 2 + ly * 5) % 240)
            return (v, v, v)
        }
        XCTAssertEqual(AutoStereoDetector.detect(from: tb), .tb360)

        let mono = makeTestBuffer(width: 128, height: 64) { x, y in
            let v = UInt8((x * 2 + y * 3) % 240)
            return (v, v, v)
        }
        XCTAssertEqual(AutoStereoDetector.detect(from: mono), .mono360)
    }

    func testIPDShiftFormulaFor61And67InchScreens() {
        let shift61 = VROpticalSettings.ipdShiftForScreenLengthMM(139.8, targetIPDMillimeters: 63.0)
        XCTAssertEqual(shift61, 0.0987, accuracy: 0.01)

        let shift67 = VROpticalSettings.ipdShiftForScreenLengthMM(154.1, targetIPDMillimeters: 63.0)
        XCTAssertEqual(shift67, 0.1823, accuracy: 0.01)
    }
}
