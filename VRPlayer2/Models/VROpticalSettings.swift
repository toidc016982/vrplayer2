import Foundation
import SwiftUI

/// Optical calibration and playback-view parameters persisted in UserDefaults.
struct VROpticalSettings: Codable, Equatable {
    var projection: VRProjectionMode = .mono360
    var eyeScale: Float = 0.95
    var ipdShift: Float = 0.0
    var verticalOffset: Float = 0.0
    var distortionK1: Float = 0.18
    var distortionK2: Float = 0.07
    var fovDegrees: Float = 90.0
    var vignetteStrength: Float = 0.15
    var touchSensitivity: Float = 1.0
    var swapEyes: Bool = false
    var showCenterLine: Bool = true
    var lockLandscapeInVR: Bool = true
    var gazeEnabled: Bool = true
    var activePresetId: String = "default"

    enum CodingKeys: String, CodingKey {
        case projection, eyeScale, ipdShift, verticalOffset
        case distortionK1, distortionK2, fovDegrees, vignetteStrength
        case touchSensitivity, swapEyes, showCenterLine, lockLandscapeInVR
        case gazeEnabled, activePresetId
    }

    init(
        projection: VRProjectionMode = .mono360,
        eyeScale: Float = 0.95,
        ipdShift: Float = 0.0,
        verticalOffset: Float = 0.0,
        distortionK1: Float = 0.18,
        distortionK2: Float = 0.07,
        fovDegrees: Float = 90.0,
        vignetteStrength: Float = 0.15,
        touchSensitivity: Float = 1.0,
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
        fovDegrees = try c.decodeIfPresent(Float.self, forKey: .fovDegrees) ?? 90.0
        vignetteStrength = try c.decodeIfPresent(Float.self, forKey: .vignetteStrength) ?? 0.15
        touchSensitivity = try c.decodeIfPresent(Float.self, forKey: .touchSensitivity) ?? 1.0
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
        return copy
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
            self.settings = VROpticalSettings()
        }
    }

    private let userDefaults: UserDefaults

    func applyPreset(_ preset: VRHeadsetPreset) {
        settings = preset.apply(to: settings)
    }

    func resetToDefault() {
        var fresh = VROpticalSettings()
        fresh.projection = settings.projection
        settings = fresh
    }

    private func save() {
        if let data = try? JSONEncoder().encode(settings) {
            userDefaults.set(data, forKey: Self.storageKey)
        }
    }
}
