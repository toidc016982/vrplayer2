import Foundation

/// Supported equirectangular VR projection layouts matching rPlayer modes.
enum VRProjectionMode: Int32, CaseIterable, Codable, Identifiable {
    case mono360 = 0
    case tb360 = 1
    case sbs360 = 2
    case sbs180 = 3
    case tb180 = 4
    case mono180 = 5

    var id: Int32 { rawValue }

    var title: String {
        switch self {
        case .mono360: return "360° Thường (2D Mono)"
        case .tb360:   return "360° 3D Trên-Dưới (OU)"
        case .sbs360:  return "360° 3D Trái-Phải (SBS)"
        case .sbs180:  return "180° 3D Trái-Phải (VR180)"
        case .tb180:   return "180° 3D Trên-Dưới (180 OU)"
        case .mono180: return "180° Thường (2D)"
        }
    }

    var shortBadge: String {
        switch self {
        case .mono360: return "360° 2D"
        case .tb360:   return "360° 3D TB"
        case .sbs360:  return "360° 3D SBS"
        case .sbs180:  return "VR180 3D"
        case .tb180:   return "180° 3D TB"
        case .mono180: return "180° 2D"
        }
    }

    var isStereoscopic3D: Bool {
        switch self {
        case .mono360, .mono180:
            return false
        case .tb360, .sbs360, .sbs180, .tb180:
            return true
        }
    }

    /// Infers projection mode from common VR filename tags (e.g., _VR180, _SBS, _TB, _3DH).
    static func detect(fromFilename filename: String) -> VRProjectionMode {
        let lower = filename.lowercased()
        let tokens = CharacterSet.alphanumerics.inverted
        let parts = lower.components(separatedBy: tokens).filter { !$0.isEmpty }
        let joined = " " + parts.joined(separator: " ") + " "

        let is180 = lower.contains("vr180")
            || lower.contains("180x180")
            || joined.contains(" 180 ")
            || joined.contains(" 180sbs ")
            || joined.contains(" 180tb ")
            || joined.contains(" mkx200 ")

        let isSBS = joined.contains(" sbs ")
            || joined.contains(" lr ")
            || joined.contains(" 3dh ")
            || joined.contains(" 180sbs ")
            || lower.contains("_sbs")
            || lower.contains("-sbs")
            || lower.contains("3d_sbs")

        let isTB = joined.contains(" tb ")
            || joined.contains(" ou ")
            || joined.contains(" 3dv ")
            || joined.contains(" 180tb ")
            || lower.contains("over_under")
            || lower.contains("top_bottom")
            || lower.contains("_tb")
            || lower.contains("_ou")

        if is180 {
            if isTB { return .tb180 }
            if isSBS || lower.contains("vr180") || lower.contains("3d") { return .sbs180 }
            return .mono180
        }

        if isTB { return .tb360 }
        if isSBS { return .sbs360 }
        return .mono360
    }
}
