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
        XCTAssertEqual(decoded.sharpness, 0.20, accuracy: 1e-5)
        XCTAssertEqual(decoded.contrast, 1.03, accuracy: 1e-5)
        XCTAssertEqual(decoded.saturation, 1.04, accuracy: 1e-5)
        XCTAssertFalse(decoded.highRefreshRateEnabled)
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

    func testAutoStereoDetectorNV12AndYUV420PAndP010() {
        func makeBiPlanar8(width: Int, height: Int, lumaAt: (Int, Int) -> UInt8) -> CVPixelBuffer {
            var pb: CVPixelBuffer?
            CVPixelBufferCreate(
                kCFAllocatorDefault, width, height,
                kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, nil, &pb
            )
            let buffer = pb!
            CVPixelBufferLockBaseAddress(buffer, [])
            let yPtr = CVPixelBufferGetBaseAddressOfPlane(buffer, 0)!.assumingMemoryBound(to: UInt8.self)
            let yBpr = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
            for y in 0..<height {
                for x in 0..<width {
                    yPtr[y * yBpr + x] = lumaAt(x, y)
                }
            }
            CVPixelBufferUnlockBaseAddress(buffer, [])
            return buffer
        }

        func makePlanar8(width: Int, height: Int, lumaAt: (Int, Int) -> UInt8) -> CVPixelBuffer {
            var pb: CVPixelBuffer?
            CVPixelBufferCreate(
                kCFAllocatorDefault, width, height,
                kCVPixelFormatType_420YpCbCr8Planar, nil, &pb
            )
            let buffer = pb!
            CVPixelBufferLockBaseAddress(buffer, [])
            let yPtr = CVPixelBufferGetBaseAddressOfPlane(buffer, 0)!.assumingMemoryBound(to: UInt8.self)
            let yBpr = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
            for y in 0..<height {
                for x in 0..<width {
                    yPtr[y * yBpr + x] = lumaAt(x, y)
                }
            }
            CVPixelBufferUnlockBaseAddress(buffer, [])
            return buffer
        }

        func makeP010(width: Int, height: Int, lumaAt: (Int, Int) -> UInt8) -> CVPixelBuffer {
            var pb: CVPixelBuffer?
            CVPixelBufferCreate(
                kCFAllocatorDefault, width, height,
                kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, nil, &pb
            )
            let buffer = pb!
            CVPixelBufferLockBaseAddress(buffer, [])
            let yPtr = CVPixelBufferGetBaseAddressOfPlane(buffer, 0)!.assumingMemoryBound(to: UInt16.self)
            let yStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0) / 2
            for y in 0..<height {
                for x in 0..<width {
                    yPtr[y * yStride + x] = UInt16(lumaAt(x, y)) << 8
                }
            }
            CVPixelBufferUnlockBaseAddress(buffer, [])
            return buffer
        }

        let nv12SBS = makeBiPlanar8(width: 128, height: 64) { x, y in
            UInt8(((x % 64) * 3 + y * 2) % 240)
        }
        XCTAssertEqual(AutoStereoDetector.detect(from: nv12SBS), .sbs180)

        let yuv420pTB = makePlanar8(width: 128, height: 64) { x, y in
            UInt8((x * 2 + (y % 32) * 5) % 240)
        }
        XCTAssertEqual(AutoStereoDetector.detect(from: yuv420pTB), .tb360)

        let p010Mono = makeP010(width: 128, height: 64) { x, y in
            UInt8((x * 2 + y * 3) % 240)
        }
        XCTAssertEqual(AutoStereoDetector.detect(from: p010Mono), .mono360)
    }

    func testMP4BoxCodecInspectionDetectsMoovAfterLargeMdat() throws {
        func makeBox(type: String, payload: Data) -> Data {
            var data = Data()
            var size = UInt32(8 + payload.count).bigEndian
            data.append(Data(bytes: &size, count: 4))
            data.append(type.data(using: .ascii)!)
            data.append(payload)
            return data
        }

        func makeSyntheticMP4(codecFourCC: String) throws -> URL {
            let sampleEntry = Data(count: 16)
            var entrySize = UInt32(24).bigEndian
            var entryHeader = Data(bytes: &entrySize, count: 4)
            entryHeader.append(codecFourCC.data(using: .ascii)!)
            entryHeader.append(sampleEntry)

            var stsdPayload = Data(count: 4) // version + flags
            var count = UInt32(1).bigEndian
            stsdPayload.append(Data(bytes: &count, count: 4))
            stsdPayload.append(entryHeader)

            let stsd = makeBox(type: "stsd", payload: stsdPayload)
            let stbl = makeBox(type: "stbl", payload: stsd)
            let minf = makeBox(type: "minf", payload: stbl)
            let mdia = makeBox(type: "mdia", payload: minf)
            let trak = makeBox(type: "trak", payload: mdia)
            let moov = makeBox(type: "moov", payload: trak)
            let ftyp = makeBox(type: "ftyp", payload: Data("isom\0\0\0\0isom".utf8))
            // Place mdat (>100KB) before moov to confirm box walker skips payload instead of truncating at 64KB.
            let mdat = makeBox(type: "mdat", payload: Data(count: 110_000))

            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent("vrplayer2_box_\(codecFourCC)_\(UUID().uuidString).mp4")
            var fileData = Data()
            fileData.append(ftyp)
            fileData.append(mdat)
            fileData.append(moov)
            try fileData.write(to: url)
            return url
        }

        let av1URL = try makeSyntheticMP4(codecFourCC: "av01")
        let hev1URL = try makeSyntheticMP4(codecFourCC: "hev1")
        let hvc1URL = try makeSyntheticMP4(codecFourCC: "hvc1")
        let avc1URL = try makeSyntheticMP4(codecFourCC: "avc1")
        defer {
            try? FileManager.default.removeItem(at: av1URL)
            try? FileManager.default.removeItem(at: hev1URL)
            try? FileManager.default.removeItem(at: hvc1URL)
            try? FileManager.default.removeItem(at: avc1URL)
        }

        XCTAssertEqual(HybridVRVideoEngine.inspectMP4Codecs(at: av1URL), ["av01"])
        XCTAssertTrue(HybridVRVideoEngine.shouldPreferFFmpeg(for: av1URL))
        XCTAssertTrue(HybridVRVideoEngine.shouldPreferFFmpeg(for: hev1URL))
        XCTAssertFalse(HybridVRVideoEngine.shouldPreferFFmpeg(for: hvc1URL))
        XCTAssertFalse(HybridVRVideoEngine.shouldPreferFFmpeg(for: avc1URL))
    }

    func testVideoHistoryStoreDeduplicatesByPathNotTitle() {
        let suiteName = "vrplayer2_test_dedup_\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = VideoHistoryStore(userDefaults: defaults)
        let url1 = URL(fileURLWithPath: "/tmp/folderA/video.mp4")
        let url2 = URL(fileURLWithPath: "/tmp/folderB/video.mp4")

        _ = store.recordOpen(url: url1, projection: .mono360)
        _ = store.recordOpen(url: url2, projection: .sbs180)
        XCTAssertEqual(store.items.count, 2)
    }

    func testFisheyeFilenameDetectionAvoidsSubstringFalsePositive() {
        XCTAssertEqual(VRProjectionMode.detect(fromFilename: "fisheye_2000.mp4"), .fisheye180SBS)
        XCTAssertEqual(VRProjectionMode.detect(fromFilename: "clip_fisheye_190.mp4"), .fisheye190SBS)
        XCTAssertEqual(VRProjectionMode.detect(fromFilename: "clip_fisheye_200.mp4"), .fisheye200SBS)
        XCTAssertEqual(VRProjectionMode.detect(fromFilename: "clip_MKX200.mp4"), .fisheye200SBS)
    }

    func testGazeHitTestSeparatesSeekRowAndButtonsAndHeadsetTapZone() {
        // Neutral center dead-zone must return .none so opening the Gaze bar never auto-triggers +10s.
        XCTAssertEqual(VRGazeMath.hitTest(relYaw: 0, relPitch: 0, hasSeekBar: true), .none)
        XCTAssertEqual(VRGazeMath.hitTest(relYaw: 0, relPitch: 2.0, hasSeekBar: true), .none)
        XCTAssertEqual(VRGazeMath.hitTest(relYaw: 0, relPitch: -2.0, hasSeekBar: true), .none)

        // Off-edge yaw on the upper seek row must return .none, never a button action.
        XCTAssertEqual(VRGazeMath.hitTest(relYaw: 27, relPitch: 8, hasSeekBar: true), .none)
        if case .seek(let frac) = VRGazeMath.hitTest(relYaw: 0, relPitch: 8, hasSeekBar: true) {
            XCTAssertEqual(frac, 0.5, accuracy: 0.01)
        } else {
            XCTFail("Expected seek hit target at center of upper row")
        }

        XCTAssertEqual(VRGazeMath.hitTest(relYaw: -20, relPitch: -8, hasSeekBar: true), .action(.skipBack))
        XCTAssertEqual(VRGazeMath.hitTest(relYaw: -10, relPitch: -8, hasSeekBar: true), .action(.playPause))
        XCTAssertEqual(VRGazeMath.hitTest(relYaw: 0, relPitch: -8, hasSeekBar: true), .action(.skipForward))
        XCTAssertEqual(VRGazeMath.hitTest(relYaw: 10, relPitch: -8, hasSeekBar: true), .action(.volumeDown))
        XCTAssertEqual(VRGazeMath.hitTest(relYaw: 20, relPitch: -8, hasSeekBar: true), .action(.volumeUp))

        // Tighter top-center mechanical button zone (y <= 32%) vs mid/lower screen HUD toggle zone.
        let screen = CGSize(width: 844, height: 390)
        XCTAssertTrue(VRMetalView.isHeadsetButtonTap(location: CGPoint(x: 422, y: 40), in: screen))
        XCTAssertFalse(VRMetalView.isHeadsetButtonTap(location: CGPoint(x: 422, y: 160), in: screen))
        XCTAssertFalse(VRMetalView.isHeadsetButtonTap(location: CGPoint(x: 60, y: 40), in: screen))
    }

    func testQuaternionRelativeLookAnglesAvoidsGimbalLockWhenLyingDown() {
        let anchor = simd_quatf(angle: 85.0 * (.pi / 180.0), axis: simd_float3(1, 0, 0))
        let turnedRight = simd_normalize(anchor * simd_quatf(angle: -20.0 * (.pi / 180.0), axis: simd_float3(0, 1, 0)))
        let rightAngles = VRMath.relativeLookAngles(from: anchor, to: turnedRight)
        XCTAssertEqual(rightAngles.yawDegrees, 20.0, accuracy: 0.05)
        XCTAssertEqual(rightAngles.pitchDegrees, 0.0, accuracy: 0.05)

        let pitchedUp = simd_normalize(anchor * simd_quatf(angle: 10.0 * (.pi / 180.0), axis: simd_float3(1, 0, 0)))
        let upAngles = VRMath.relativeLookAngles(from: anchor, to: pitchedUp)
        XCTAssertEqual(upAngles.yawDegrees, 0.0, accuracy: 0.05)
        XCTAssertEqual(upAngles.pitchDegrees, 10.0, accuracy: 0.05)
    }

    func testOpticalSettingsBackwardCompatibilityIncludesBackendPreference() throws {
        let legacyJSON = """
        {
          "projection": 3,
          "eyeScale": 0.9
        }
        """.data(using: .utf8)!
        let decoded = try JSONDecoder().decode(VROpticalSettings.self, from: legacyJSON)
        XCTAssertEqual(decoded.backendPreference, .auto)
        XCTAssertEqual(MemoryLayout<VRUniforms>.stride, 144)
    }

    func testResetToDefaultPreservesProjectionAndBackendPreference() {
        let suiteName = "vrplayer2_test_reset_\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = VROpticalSettingsStore(userDefaults: defaults)
        store.settings.projection = .tb360
        store.settings.backendPreference = .ffmpeg
        store.settings.distortionK1 = 0.40
        store.settings.sharpness = 0.85

        store.resetToDefault()
        XCTAssertEqual(store.settings.projection, .tb360)
        XCTAssertEqual(store.settings.backendPreference, .ffmpeg)
        XCTAssertEqual(store.settings.sharpness, 0.20, accuracy: 1e-5)
        XCTAssertEqual(store.settings.contrast, 1.03, accuracy: 1e-5)
        XCTAssertEqual(store.settings.saturation, 1.04, accuracy: 1e-5)
        XCTAssertEqual(store.settings.distortionK1, 0.18, accuracy: 1e-5)
    }

    func testOpticalSettingsV2MigrationUpdatesUntouchedLegacyDefaultsOnly() throws {
        let suiteA = "vrplayer2_test_migA_\(UUID().uuidString)"
        let defaultsA = UserDefaults(suiteName: suiteA)!
        defer { defaultsA.removePersistentDomain(forName: suiteA) }

        let oldDefault = VROpticalSettings(
            fovDegrees: 84.0,
            sharpness: 0.45,
            contrast: 1.06,
            saturation: 1.08,
            activePresetId: "default"
        )
        defaultsA.set(try JSONEncoder().encode(oldDefault), forKey: "vrplayer2_optical_settings_v1")
        let migratedStore = VROpticalSettingsStore(userDefaults: defaultsA)
        XCTAssertEqual(migratedStore.settings.sharpness, 0.20, accuracy: 1e-5)
        XCTAssertEqual(migratedStore.settings.contrast, 1.03, accuracy: 1e-5)
        XCTAssertEqual(migratedStore.settings.saturation, 1.04, accuracy: 1e-5)

        // Custom user tuning must NOT be overwritten by migration.
        let suiteB = "vrplayer2_test_migB_\(UUID().uuidString)"
        let defaultsB = UserDefaults(suiteName: suiteB)!
        defer { defaultsB.removePersistentDomain(forName: suiteB) }

        let customSettings = VROpticalSettings(
            fovDegrees: 92.0,
            sharpness: 0.65,
            contrast: 1.10,
            saturation: 1.12,
            activePresetId: "default"
        )
        defaultsB.set(try JSONEncoder().encode(customSettings), forKey: "vrplayer2_optical_settings_v1")
        let customStore = VROpticalSettingsStore(userDefaults: defaultsB)
        XCTAssertEqual(customStore.settings.sharpness, 0.65, accuracy: 1e-5)
        XCTAssertEqual(customStore.settings.contrast, 1.10, accuracy: 1e-5)
        XCTAssertEqual(customStore.settings.saturation, 1.12, accuracy: 1e-5)
    }

    func testSlerpCameraSmoothsSmallAnglesAndSnapsLargeJumps() {
        let start = simd_quatf(angle: 0, axis: simd_float3(0, 1, 0))
        let smallTarget = simd_quatf(angle: 10.0 * (.pi / 180.0), axis: simd_float3(0, 1, 0))
        let smoothed = VRMath.slerpCamera(from: start, to: smallTarget, dt: 1.0 / 60.0)
        let smoothedAngle = acos(min(1, max(-1, simd_dot(start.vector, smoothed.vector)))) * 2.0 * (180.0 / .pi)
        XCTAssertGreaterThan(smoothedAngle, 0.1)
        XCTAssertLessThan(smoothedAngle, 10.0)

        let largeTarget = simd_quatf(angle: 90.0 * (.pi / 180.0), axis: simd_float3(0, 1, 0))
        let snapped = VRMath.slerpCamera(from: start, to: largeTarget, dt: 1.0 / 60.0)
        XCTAssertEqual(abs(simd_dot(snapped.vector, largeTarget.vector)), 1.0, accuracy: 1e-4)
    }

    func testVideoHistoryStoreMatchesExistingItemAndDocumentsFallback() {
        let suiteName = "vrplayer2_test_docs_\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = VideoHistoryStore(userDefaults: defaults)
        let oldContainerURL = URL(fileURLWithPath: "/var/mobile/Containers/Data/Application/OLD-UUID/Documents/clip_vr.mp4")
        let newContainerURL = URL(fileURLWithPath: "/var/mobile/Containers/Data/Application/NEW-UUID/Documents/clip_vr.mp4")

        let created = store.recordOpen(url: oldContainerURL, projection: .tb360)
        XCTAssertEqual(store.existingItem(for: newContainerURL)?.id, created.id)
        XCTAssertEqual(store.existingItem(for: newContainerURL)?.projectionMode, .tb360)

        let updated = store.recordOpen(url: newContainerURL, projection: .sbs180)
        XCTAssertEqual(store.items.count, 1)
        XCTAssertEqual(updated.id, created.id)
    }
}
