import Foundation
import SwiftUI
import UIKit

/// Optical calibration, 3D convergence, and image enhancement parameters persisted in UserDefaults.
struct VROpticalSettings: Codable, Equatable {
    var projection: VRProjectionMode = .mono360
    var eyeScale: Float = 0.95
    var ipdShift: Float = 0.0
    var verticalOffset: Float = 0.0
    var distortionK1: Float = 0.18
    var distortionK2: Float = 0.07
    var fovDegrees: Float = 84.0
    var vignetteStrength: Float = 0.15
    var touchSensitivity: Float = 1.0
    var stereoConvergence: Float = 0.0
    var sharpness: Float = 0.45
    var contrast: Float = 1.06
    var saturation: Float = 1.08
    var brightness: Float = 0.0
    var swapEyes: Bool = false
    var showCenterLine: Bool = true
    var lockLandscapeInVR: Bool = true
    var gazeEnabled: Bool = true
    var activePresetId: String = "default"

    enum CodingKeys: String, CodingKey {
        case projection, eyeScale, ipdShift, verticalOffset
        case distortionK1, distortionK2, fovDegrees, vignetteStrength
        case touchSensitivity, stereoConvergence, sharpness, contrast, saturation, brightness
        case swapEyes, showCenterLine, lockLandscapeInVR
        case gazeEnabled, activePresetId
    }

    init(
        projection: VRProjectionMode = .mono360,
        eyeScale: Float = 0.95,
        ipdShift: Float = 0.0,
        verticalOffset: Float = 0.0,
        distortionK1: Float = 0.18,
        distortionK2: Float = 0.07,
        fovDegrees: Float = 84.0,
        vignetteStrength: Float = 0.15,
        touchSensitivity: Float = 1.0,
        stereoConvergence: Float = 0.0,
        sharpness: Float = 0.45,
        contrast: Float = 1.06,
        saturation: Float = 1.08,
        brightness: Float = 0.0,
        swapEyes: Bool = false,
        showCenterLine: Bool = true,
        lockLandscapeInVR: Bool = true,
        gazeEnabled: Bool = true,
        activePresetId: String = "default"
    ) {
        self.projection = projection
        self.eyeScale = eyeScale
        self.ipdShift = ipdShift
        self.verticalOffset = verticalOffset
        self.distortionK1 = distortionK1
        self.distortionK2 = distortionK2
        self.fovDegrees = fovDegrees
        self.vignetteStrength = vignetteStrength
        self.touchSensitivity = touchSensitivity
        self.stereoConvergence = stereoConvergence
        self.sharpness = sharpness
        self.contrast = contrast
        self.saturation = saturation
        self.brightness = brightness
        self.swapEyes = swapEyes
        self.showCenterLine = showCenterLine
        self.lockLandscapeInVR = lockLandscapeInVR
        self.gazeEnabled = gazeEnabled
        self.activePresetId = activePresetId
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        projection = try c.decodeIfPresent(VRProjectionMode.self, forKey: .projection) ?? .mono360
        eyeScale = try c.decodeIfPresent(Float.self, forKey: .eyeScale) ?? 0.95
        ipdShift = try c.decodeIfPresent(Float.self, forKey: .ipdShift) ?? 0.0
        verticalOffset = try c.decodeIfPresent(Float.self, forKey: .verticalOffset) ?? 0.0
        distortionK1 = try c.decodeIfPresent(Float.self, forKey: .distortionK1) ?? 0.18
        distortionK2 = try c.decodeIfPresent(Float.self, forKey: .distortionK2) ?? 0.07
        fovDegrees = try c.decodeIfPresent(Float.self, forKey: .fovDegrees) ?? 84.0
        vignetteStrength = try c.decodeIfPresent(Float.self, forKey: .vignetteStrength) ?? 0.15
        touchSensitivity = try c.decodeIfPresent(Float.self, forKey: .touchSensitivity) ?? 1.0
        stereoConvergence = try c.decodeIfPresent(Float.self, forKey: .stereoConvergence) ?? 0.0
        sharpness = try c.decodeIfPresent(Float.self, forKey: .sharpness) ?? 0.45
        contrast = try c.decodeIfPresent(Float.self, forKey: .contrast) ?? 1.06
        saturation = try c.decodeIfPresent(Float.self, forKey: .saturation) ?? 1.08
        brightness = try c.decodeIfPresent(Float.self, forKey: .brightness) ?? 0.0
        swapEyes = try c.decodeIfPresent(Bool.self, forKey: .swapEyes) ?? false
        showCenterLine = try c.decodeIfPresent(Bool.self, forKey: .showCenterLine) ?? true
        lockLandscapeInVR = try c.decodeIfPresent(Bool.self, forKey: .lockLandscapeInVR) ?? true
        gazeEnabled = try c.decodeIfPresent(Bool.self, forKey: .gazeEnabled) ?? true
        activePresetId = try c.decodeIfPresent(String.self, forKey: .activePresetId) ?? "default"
    }

    func clamped() -> VROpticalSettings {
        var copy = self
        copy.eyeScale = min(max(eyeScale, 0.60), 1.35)
        copy.ipdShift = min(max(ipdShift, -0.20), 0.20)
        copy.verticalOffset = min(max(verticalOffset, -0.20), 0.20)
        copy.distortionK1 = min(max(distortionK1, 0.00), 0.50)
        copy.distortionK2 = min(max(distortionK2, 0.00), 0.30)
        copy.fovDegrees = min(max(fovDegrees, 60.0), 120.0)
        copy.vignetteStrength = min(max(vignetteStrength, 0.00), 1.00)
        copy.touchSensitivity = min(max(touchSensitivity, 0.30), 2.50)
        copy.stereoConvergence = min(max(stereoConvergence, -0.08), 0.08)
        copy.sharpness = min(max(sharpness, 0.00), 1.00)
        copy.contrast = min(max(contrast, 0.70), 1.40)
        copy.saturation = min(max(saturation, 0.50), 1.50)
        copy.brightness = min(max(brightness, -0.25), 0.25)
        return copy
    }

    /// Computes IPD shift from physical screen length in millimeters to align virtual eye centers to target IPD (~63mm).
    static func ipdShiftForScreenLengthMM(
        _ screenLengthMM: Float,
        targetIPDMillimeters: Float = 63.0
    ) -> Float {
        let halfWidthMM = max(40.0, screenLengthMM * 0.5)
        return min(max((halfWidthMM - targetIPDMillimeters) / halfWidthMM, -0.15), 0.20)
    }

    /// Computes recommended IPD shift to align virtual eye centers to ~63mm based on physical screen length.
    static func recommendedOpticalCalibrationForCurrentDevice(
        targetIPDMillimeters: Float = 63.0
    ) -> (ipdShift: Float, eyeScale: Float, fovDegrees: Float) {
        let native = UIScreen.main.nativeBounds
        let longestPx = Float(max(native.width, native.height))
        let scale = Float(UIScreen.main.scale)
        let ppi: Float = (scale >= 3.0) ? (longestPx >= 2700 ? 458.0 : 460.0) : 326.0
        let screenLengthMM = (longestPx / ppi) * 25.4
        let shift = ipdShiftForScreenLengthMM(screenLengthMM, targetIPDMillimeters: targetIPDMillimeters)
        let isLargeScreen = screenLengthMM >= 145.0
        return (shift, isLargeScreen ? 0.88 : 0.92, isLargeScreen ? 82.0 : 84.0)
    }
}

/// Observable store synchronizing VROpticalSettings with UserDefaults.
final class VROpticalSettingsStore: ObservableObject {
    private static let storageKey = "vrplayer2_optical_settings_v1"

    @Published var settings: VROpticalSettings {
        didSet {
            let clamped = settings.clamped()
            if clamped != settings {
                settings = clamped
                return
            }
            save()
        }
    }

    init(userDefaults: UserDefaults = .standard) {
        self.userDefaults = userDefaults
        if let data = userDefaults.data(forKey: Self.storageKey),
           let decoded = try? JSONDecoder().decode(VROpticalSettings.self, from: data) {
            self.settings = decoded.clamped()
        } else {
            var initial = VROpticalSettings()
            let cal = VROpticalSettings.recommendedOpticalCalibrationForCurrentDevice()
            initial.ipdShift = cal.ipdShift
            initial.eyeScale = cal.eyeScale
            initial.fovDegrees = cal.fovDegrees
            self.settings = initial.clamped()
        }
    }

    private let userDefaults: UserDefaults

    func applyPreset(_ preset: VRHeadsetPreset) {
        settings = preset.apply(to: settings)
    }

    func applyAutoIPDCalibration() {
        let cal = VROpticalSettings.recommendedOpticalCalibrationForCurrentDevice()
        var updated = settings
        updated.ipdShift = cal.ipdShift
        updated.eyeScale = cal.eyeScale
        updated.fovDegrees = cal.fovDegrees
        updated.activePresetId = "auto63"
        settings = updated
    }

    func resetToDefault() {
        var fresh = VROpticalSettings()
        fresh.projection = settings.projection
        let cal = VROpticalSettings.recommendedOpticalCalibrationForCurrentDevice()
        fresh.ipdShift = cal.ipdShift
        fresh.eyeScale = cal.eyeScale
        fresh.fovDegrees = cal.fovDegrees
        settings = fresh
    }

    private func save() {
        if let data = try? JSONEncoder().encode(settings) {
            userDefaults.set(data, forKey: Self.storageKey)
        }
    }
}
