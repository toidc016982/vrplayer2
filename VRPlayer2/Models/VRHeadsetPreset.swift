import Foundation

/// Pre-calibrated optical profiles for popular mobile VR headsets.
struct VRHeadsetPreset: Identifiable, Equatable {
    let id: String
    let name: String
    let subtitle: String
    let eyeScale: Float
    let ipdShift: Float
    let verticalOffset: Float
    let distortionK1: Float
    let distortionK2: Float
    let fovDegrees: Float
    let vignetteStrength: Float

    /// Applies optical lens parameters while preserving user's projection mode and UX toggles.
    func apply(to current: VROpticalSettings) -> VROpticalSettings {
        var updated = current
        updated.eyeScale = eyeScale
        updated.ipdShift = ipdShift
        updated.verticalOffset = verticalOffset
        updated.distortionK1 = distortionK1
        updated.distortionK2 = distortionK2
        updated.fovDegrees = fovDegrees
        updated.vignetteStrength = vignetteStrength
        updated.activePresetId = id
        return updated.clamped()
    }

    static let allPresets: [VRHeadsetPreset] = [
        VRHeadsetPreset(
            id: "default",
            name: "Mặc định",
            subtitle: "Cân bằng cho đa số kính VR",
            eyeScale: 0.95,
            ipdShift: 0.0,
            verticalOffset: 0.0,
            distortionK1: 0.18,
            distortionK2: 0.07,
            fovDegrees: 84,
            vignetteStrength: 0.15
        ),
        VRHeadsetPreset(
            id: "iphone61",
            name: "iPhone 6.1\"",
            subtitle: "Tự căn tâm mắt 63mm cho màn 6.1\"",
            eyeScale: 0.92,
            ipdShift: 0.10,
            verticalOffset: 0.0,
            distortionK1: 0.15,
            distortionK2: 0.05,
            fovDegrees: 84,
            vignetteStrength: 0.12
        ),
        VRHeadsetPreset(
            id: "promax67",
            name: "iPhone Pro Max 6.7\"",
            subtitle: "Tự căn tâm mắt 63mm, nét tâm kính",
            eyeScale: 0.88,
            ipdShift: 0.18,
            verticalOffset: 0.0,
            distortionK1: 0.14,
            distortionK2: 0.05,
            fovDegrees: 82,
            vignetteStrength: 0.10
        ),
        VRHeadsetPreset(
            id: "vrbox2",
            name: "VR Box 2.0",
            subtitle: "Góc hẹp hơn, giảm méo viền",
            eyeScale: 0.90,
            ipdShift: 0.01,
            verticalOffset: 0.0,
            distortionK1: 0.14,
            distortionK2: 0.05,
            fovDegrees: 85,
            vignetteStrength: 0.18
        ),
        VRHeadsetPreset(
            id: "cardboard2",
            name: "Cardboard v2",
            subtitle: "Thấu kính 34mm, méo cong mạnh",
            eyeScale: 0.98,
            ipdShift: 0.0,
            verticalOffset: 0.0,
            distortionK1: 0.28,
            distortionK2: 0.12,
            fovDegrees: 95,
            vignetteStrength: 0.20
        ),
        VRHeadsetPreset(
            id: "shinecon",
            name: "VR Shinecon",
            subtitle: "G04 / G07 — sắc nét toàn khung",
            eyeScale: 0.92,
            ipdShift: 0.0,
            verticalOffset: 0.0,
            distortionK1: 0.16,
            distortionK2: 0.06,
            fovDegrees: 88,
            vignetteStrength: 0.14
        ),
        VRHeadsetPreset(
            id: "bobovr",
            name: "BoboVR Z4/Z6",
            subtitle: "FOV rộng, thấu kính lớn",
            eyeScale: 0.96,
            ipdShift: 0.0,
            verticalOffset: 0.0,
            distortionK1: 0.22,
            distortionK2: 0.09,
            fovDegrees: 100,
            vignetteStrength: 0.12
        ),
        VRHeadsetPreset(
            id: "flat",
            name: "Không méo",
            subtitle: "Thấu kính phẳng / xem 2 mắt",
            eyeScale: 1.00,
            ipdShift: 0.0,
            verticalOffset: 0.0,
            distortionK1: 0.00,
            distortionK2: 0.00,
            fovDegrees: 90,
            vignetteStrength: 0.00
        )
    ]
}
