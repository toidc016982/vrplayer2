import simd
import SwiftUI
import UIKit

/// Pure angular math and hit-testing for the headset-button-toggled centered VR Gaze bar.
enum VRGazeMath {
    static func normalizedDeltaAngle(from anchor: Float, to current: Float) -> Float {
        var diff = current - anchor
        while diff > 180 { diff -= 360 }
        while diff < -180 { diff += 360 }
        return diff
    }

    enum HitTarget: Equatable {
        case none
        case seek(fraction: Double)
        case action(VRGazeOverlay.GazeAction)
    }

    /// Maps head-relative yaw/pitch (degrees from the quaternion anchor captured when the VR button was pressed)
    /// to either the upper Seek Bar row (`+3.5°...+15°`), neutral center dead-zone (`-3.5°...+3.5°`),
    /// or the lower 5-button row (`-15°...-3.5°`).
    static func hitTest(relYaw: Float, relPitch: Float, hasSeekBar: Bool) -> HitTarget {
        if relPitch >= 3.5 && relPitch <= 15.0 {
            guard hasSeekBar, abs(relYaw) <= 26.0 else { return .none }
            let frac = Double(min(max((relYaw + 26.0) / 52.0, 0.0), 1.0))
            return .seek(fraction: frac)
        }
        if relPitch >= -15.0 && relPitch <= -3.5 {
            if let matched = VRGazeOverlay.GazeAction.allCases.first(where: { abs(relYaw - $0.targetYaw) <= 4.5 }) {
                return .action(matched)
            }
            return .none
        }
        return .none
    }
}

/// Stereo centered eye-look (Gaze) bar toggled strictly by the VR headset's top-center mechanical button.
struct VRGazeOverlay: View {
    enum GazeAction: Int, CaseIterable, Equatable {
        case skipBack = 0
        case playPause = 1
        case skipForward = 2
        case volumeDown = 3
        case volumeUp = 4

        var targetYaw: Float {
            switch self {
            case .skipBack:    return -20
            case .playPause:   return -10
            case .skipForward: return 0
            case .volumeDown:  return 10
            case .volumeUp:    return 20
            }
        }

        var label: String {
            switch self {
            case .skipBack:    return "-10s"
            case .playPause:   return "Phát/Dừng"
            case .skipForward: return "+10s"
            case .volumeDown:  return "Âm -"
            case .volumeUp:    return "Âm +"
            }
        }

        func icon(isPlaying: Bool) -> String {
            switch self {
            case .skipBack:    return "gobackward.10"
            case .playPause:   return isPlaying ? "pause.fill" : "play.fill"
            case .skipForward: return "goforward.10"
            case .volumeDown:  return "speaker.minus.fill"
            case .volumeUp:    return "speaker.plus.fill"
            }
        }
    }

    let motionTracker: MotionTracker
    let ipdShift: Float
    let isPlaying: Bool
    let duration: Double
    let currentTime: Double
    let onAction: (GazeAction) -> Void
    let onSeek: (Double) -> Void

    @State private var anchorQuat = simd_quatf(ix: 0, iy: 0, iz: 0, r: 1)
    @State private var relYaw: Float = 0
    @State private var relPitch: Float = 0

    @State private var hoveredAction: GazeAction?
    @State private var hoveredSeekFraction: Double?
    @State private var dwellProgress: CGFloat = 0
    @State private var cooldownUntil: Date = .distantPast

    private let dwellDuration: TimeInterval = 1.2
    private let sampleInterval: TimeInterval = 0.05
    private let timer = Timer.publish(every: 0.05, on: .main, in: .common).autoconnect()

    var body: some View {
        GeometryReader { geo in
            let eyeWidth = geo.size.width * 0.5
            let ipdOffsetPx = CGFloat(ipdShift) * eyeWidth * 0.5

            // Match VRShaders.metal IPD shift direction: left eye (+), right eye (-).
            HStack(spacing: 0) {
                eyeLayer(eyeWidth: eyeWidth, height: geo.size.height, ipdOffsetPx: ipdOffsetPx)
                eyeLayer(eyeWidth: eyeWidth, height: geo.size.height, ipdOffsetPx: -ipdOffsetPx)
            }
        }
        .allowsHitTesting(false)
        .onAppear {
            captureAnchor()
        }
        .onReceive(timer) { _ in
            updateGazeState()
        }
    }

    private func captureAnchor() {
        anchorQuat = motionTracker.currentCameraQuaternion()
        relYaw = 0
        relPitch = 0
        resetHoverState()
        cooldownUntil = Date().addingTimeInterval(0.35)
    }

    private func resetHoverState() {
        hoveredAction = nil
        hoveredSeekFraction = nil
        dwellProgress = 0
    }

    @ViewBuilder
    private func eyeLayer(eyeWidth: CGFloat, height: CGFloat, ipdOffsetPx: CGFloat) -> some View {
        let dockWidth = min(eyeWidth * 0.88, 286)
        let cursorX = CGFloat(min(max(relYaw / 26.0, -1.0), 1.0)) * (dockWidth * 0.44)
        let hasSeekBar = duration > 1
        // With symmetric 42pt Seek Bar + 14pt neutral gap + 42pt button row (center = 0pt in gap):
        // relPitch = 0° -> 0pt, +9.25° -> -28pt (center of Seek Bar), -9.25° -> +28pt (center of buttons).
        let cursorY: CGFloat = hasSeekBar
            ? CGFloat(min(max(-relPitch / 9.25, -1.2), 1.2)) * 28.0
            : CGFloat(min(max(-(relPitch + 9.25) / 9.25, -1.0), 1.0)) * 20.0
        // Position the control bar near eye center (~45% from bottom — sharpest VR lens sweet spot).
        let centerVerticalShift = height * 0.05

        ZStack {
            VStack(spacing: 14) {
                if hasSeekBar {
                    seekBarView(width: dockWidth - 18)
                        .frame(height: 42)
                }
                HStack(spacing: 5) {
                    ForEach(GazeAction.allCases, id: \.rawValue) { action in
                        let isHovered = (hoveredAction == action)
                        VStack(spacing: 3) {
                            Image(systemName: action.icon(isPlaying: isPlaying))
                                .font(.system(size: 13, weight: .bold))
                            Text(action.label)
                                .font(.system(size: 8.5, weight: .semibold))
                                .lineLimit(1)
                        }
                        .frame(width: (dockWidth - 36) / 5.0, height: 42)
                        .background(isHovered ? Color.cyan.opacity(0.45) : Color.black.opacity(0.76))
                        .overlay(
                            RoundedRectangle(cornerRadius: 8)
                                .stroke(isHovered ? Color.cyan : Color.white.opacity(0.24), lineWidth: isHovered ? 1.5 : 1)
                        )
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                        .foregroundColor(.white)
                    }
                }
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 9)
            .frame(width: dockWidth)
            .background(Color.black.opacity(0.62))
            .overlay(
                RoundedRectangle(cornerRadius: 14)
                    .stroke(Color.white.opacity(0.20), lineWidth: 1)
            )
            .clipShape(RoundedRectangle(cornerRadius: 14))
            .offset(x: ipdOffsetPx, y: centerVerticalShift)

            reticleView
                .offset(x: ipdOffsetPx + cursorX, y: centerVerticalShift + cursorY)
        }
        .frame(width: eyeWidth, height: height)
        .clipped()
    }

    private var reticleView: some View {
        ZStack {
            Circle()
                .fill((hoveredAction != nil || hoveredSeekFraction != nil) ? Color.cyan : Color.white.opacity(0.95))
                .frame(width: 8, height: 8)

            if (hoveredAction != nil || hoveredSeekFraction != nil) && dwellProgress > 0 {
                Circle()
                    .trim(from: 0, to: dwellProgress)
                    .stroke(Color.cyan, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                    .frame(width: 26, height: 26)
                    .rotationEffect(.degrees(-90))
            }
        }
    }

    private func seekBarView(width: CGFloat) -> some View {
        let currentFrac = min(max(currentTime / max(1, duration), 0), 1)
        let previewTime = (hoveredSeekFraction ?? currentFrac) * duration
        let isHovered = (hoveredSeekFraction != nil)

        return VStack(spacing: 4) {
            HStack {
                Text(formatTime(currentTime))
                Spacer()
                if let hoveredSeekFraction {
                    Text("Tua → \(formatTime(hoveredSeekFraction * duration))")
                        .foregroundColor(.cyan)
                } else {
                    Text("Nhìn thanh để tua • Nhấn nút kính để đóng")
                        .foregroundColor(.white.opacity(0.68))
                        .lineLimit(1)
                }
                Spacer()
                Text(formatTime(duration))
            }
            .font(.system(size: 8.5, weight: .semibold).monospacedDigit())
            .foregroundColor(.white.opacity(0.92))

            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.white.opacity(0.24))
                    .frame(width: width, height: 8)
                Capsule()
                    .fill(Color.cyan)
                    .frame(width: max(4, width * CGFloat(currentFrac)), height: 8)
                if let hoveredSeekFraction {
                    Circle()
                        .fill(Color.white)
                        .frame(width: 12, height: 12)
                        .offset(x: max(0, min(width - 12, width * CGFloat(hoveredSeekFraction) - 6)))
                }
            }
            .overlay(
                Capsule()
                    .stroke(isHovered ? Color.cyan : Color.clear, lineWidth: 1.2)
            )
            .accessibilityLabel(Text(formatTime(previewTime)))
        }
    }

    private func updateGazeState() {
        let now = Date()
        let (rYaw, rPitch) = VRMath.relativeLookAngles(
            from: anchorQuat,
            to: motionTracker.currentCameraQuaternion()
        )
        relYaw = rYaw
        relPitch = rPitch

        guard now >= cooldownUntil else {
            dwellProgress = 0
            return
        }

        let target = VRGazeMath.hitTest(relYaw: relYaw, relPitch: relPitch, hasSeekBar: duration > 1)
        switch target {
        case .seek(let frac):
            hoveredAction = nil
            if let prev = hoveredSeekFraction, abs(prev - frac) <= 0.06 {
                let next = dwellProgress + CGFloat(sampleInterval / dwellDuration)
                if next >= 1.0 {
                    let targetSec = frac * duration
                    dwellProgress = 0
                    hoveredSeekFraction = nil
                    cooldownUntil = now.addingTimeInterval(1.0)
                    UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                    onSeek(targetSec)
                } else {
                    dwellProgress = next
                    hoveredSeekFraction = frac
                }
            } else {
                hoveredSeekFraction = frac
                dwellProgress = 0.05
            }

        case .action(let matched):
            hoveredSeekFraction = nil
            if hoveredAction == matched {
                let next = dwellProgress + CGFloat(sampleInterval / dwellDuration)
                if next >= 1.0 {
                    dwellProgress = 0
                    hoveredAction = nil
                    cooldownUntil = now.addingTimeInterval(1.0)
                    UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                    onAction(matched)
                } else {
                    dwellProgress = next
                }
            } else {
                hoveredAction = matched
                dwellProgress = 0.05
            }

        case .none:
            hoveredAction = nil
            hoveredSeekFraction = nil
            dwellProgress = 0
        }
    }

    private func formatTime(_ seconds: Double) -> String {
        guard seconds.isFinite && seconds >= 0 else { return "00:00" }
        let total = Int(seconds)
        return String(format: "%02d:%02d", total / 60, total % 60)
    }
}
