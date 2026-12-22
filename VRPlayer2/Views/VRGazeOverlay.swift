import SwiftUI
import UIKit

/// Pure angular math for anchored VR Gaze tracking across ±180° yaw wrap-around.
enum VRGazeMath {
    static func normalizedDeltaAngle(from anchor: Float, to current: Float) -> Float {
        var diff = current - anchor
        while diff > 180 { diff -= 360 }
        while diff < -180 { diff += 360 }
        return diff
    }
}

/// Stereo eye-look (Gaze) reticle + anchored downward-looking 6-button VR dock + Gaze Seek Bar (1.2s dwell).
struct VRGazeOverlay: View {
    enum GazeAction: Int, CaseIterable {
        case skipBack = 0
        case playPause = 1
        case skipForward = 2
        case recenter = 3
        case cycleProjection = 4
        case exitLibrary = 5

        var targetYaw: Float {
            switch self {
            case .skipBack: return -25
            case .playPause: return -15
            case .skipForward: return -5
            case .recenter: return 5
            case .cycleProjection: return 15
            case .exitLibrary: return 25
            }
        }

        var label: String {
            switch self {
            case .skipBack: return "-10s"
            case .playPause: return "Phát/Dừng"
            case .skipForward: return "+10s"
            case .recenter: return "Đặt lại"
            case .cycleProjection: return "Đổi 3D"
            case .exitLibrary: return "Thoát"
            }
        }

        func icon(isPlaying: Bool) -> String {
            switch self {
            case .skipBack: return "gobackward.10"
            case .playPause: return isPlaying ? "pause.fill" : "play.fill"
            case .skipForward: return "goforward.10"
            case .recenter: return "scope"
            case .cycleProjection: return "view.3d"
            case .exitLibrary: return "xmark.circle"
            }
        }
    }

    let motionTracker: MotionTracker
    let ipdShift: Float
    let isPlaying: Bool
    let duration: Double
    let currentTime: Double
    let projectionBadge: String
    let onAction: (GazeAction) -> Void
    let onSeek: (Double) -> Void

    @State private var dockVisible: Bool = false
    @State private var dockAnchorYaw: Float = 0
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
        .onReceive(timer) { _ in
            updateGazeState()
        }
    }

    @ViewBuilder
    private func eyeLayer(eyeWidth: CGFloat, height: CGFloat, ipdOffsetPx: CGFloat) -> some View {
        let dockWidth = min(eyeWidth * 0.88, 290)
        let cursorX = CGFloat(min(max(relYaw / 30.0, -1.0), 1.0)) * (dockWidth * 0.45)
        let cursorY: CGFloat = dockVisible
            ? CGFloat(min(max((-relPitch - 22.0) / 14.0, -0.5), 0.7)) * 26.0
            : 0

        ZStack {
            // Gaze dock (Seek Bar + 6 buttons) anchored to head yaw when looking down
            if dockVisible {
                VStack {
                    Spacer()
                    VStack(spacing: 6) {
                        if duration > 1 {
                            seekBarView(width: dockWidth - 16)
                        }
                        HStack(spacing: 4) {
                            ForEach(GazeAction.allCases, id: \.rawValue) { action in
                                let isHovered = (hoveredAction == action)
                                VStack(spacing: 2) {
                                    Image(systemName: action.icon(isPlaying: isPlaying))
                                        .font(.system(size: 11, weight: .bold))
                                    Text(action == .cycleProjection ? projectionBadge : action.label)
                                        .font(.system(size: 7.5, weight: .semibold))
                                        .lineLimit(1)
                                }
                                .frame(width: (dockWidth - 36) / 6.0, height: 36)
                                .background(isHovered ? Color.cyan.opacity(0.45) : Color.black.opacity(0.74))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 7)
                                        .stroke(isHovered ? Color.cyan : Color.white.opacity(0.22), lineWidth: isHovered ? 1.5 : 1)
                                )
                                .clipShape(RoundedRectangle(cornerRadius: 7))
                                .foregroundColor(.white)
                            }
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 7)
                    .frame(width: dockWidth)
                    .background(Color.black.opacity(0.55))
                    .clipShape(RoundedRectangle(cornerRadius: 12))
                    .offset(x: ipdOffsetPx)
                    .padding(.bottom, max(22, height * 0.10))
                }
                .transition(.opacity)
            }

            // Moving gaze reticle + dwell progress ring
            VStack {
                if dockVisible {
                    Spacer()
                    reticleView
                        .offset(x: ipdOffsetPx + cursorX, y: -max(36, height * 0.10 + 18) + cursorY)
                } else {
                    reticleView
                        .offset(x: ipdOffsetPx)
                }
            }
        }
        .frame(width: eyeWidth, height: height)
        .clipped()
    }

    private var reticleView: some View {
        ZStack {
            Circle()
                .fill((hoveredAction != nil || hoveredSeekFraction != nil) ? Color.cyan : Color.white.opacity(dockVisible ? 0.9 : 0.30))
                .frame(width: dockVisible ? 7 : 4, height: dockVisible ? 7 : 4)

            if (hoveredAction != nil || hoveredSeekFraction != nil) && dwellProgress > 0 {
                Circle()
                    .trim(from: 0, to: dwellProgress)
                    .stroke(Color.cyan, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                    .frame(width: 24, height: 24)
                    .rotationEffect(.degrees(-90))
            }
        }
    }

    private func seekBarView(width: CGFloat) -> some View {
        let currentFrac = min(max(currentTime / max(1, duration), 0), 1)
        let previewTime = (hoveredSeekFraction ?? currentFrac) * duration
        let isHovered = (hoveredSeekFraction != nil)

        return VStack(spacing: 3) {
            HStack {
                Text(formatTime(currentTime))
                Spacer()
                if let hoveredSeekFraction {
                    Text("Tua → \(formatTime(hoveredSeekFraction * duration))")
                        .foregroundColor(.cyan)
                } else {
                    Text("Nhìn thanh để tua")
                        .foregroundColor(.white.opacity(0.65))
                }
                Spacer()
                Text(formatTime(duration))
            }
            .font(.system(size: 8.5, weight: .semibold).monospacedDigit())
            .foregroundColor(.white.opacity(0.9))

            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.white.opacity(0.22))
                    .frame(width: width, height: 6)
                Capsule()
                    .fill(Color.cyan)
                    .frame(width: max(4, width * CGFloat(currentFrac)), height: 6)
                if let hoveredSeekFraction {
                    Circle()
                        .fill(Color.white)
                        .frame(width: 10, height: 10)
                        .offset(x: max(0, min(width - 10, width * CGFloat(hoveredSeekFraction) - 5)))
                }
            }
            .overlay(
                Capsule()
                    .stroke(isHovered ? Color.cyan : Color.clear, lineWidth: 1)
            )
            .accessibilityLabel(Text(formatTime(previewTime)))
        }
    }

    private func updateGazeState() {
        let now = Date()
        let (yaw, pitch) = motionTracker.currentLookAngles()

        // Hysteresis prevents flicker at the threshold angle; anchor yaw when dock opens.
        let shouldShow = dockVisible ? (pitch < -14) : (pitch < -22)
        if shouldShow != dockVisible {
            if shouldShow {
                dockAnchorYaw = yaw
            }
            withAnimation(.easeInOut(duration: 0.18)) {
                dockVisible = shouldShow
            }
            if !shouldShow {
                hoveredAction = nil
                hoveredSeekFraction = nil
                dwellProgress = 0
                return
            }
        }

        guard dockVisible else { return }

        relYaw = VRGazeMath.normalizedDeltaAngle(from: dockAnchorYaw, to: yaw)
        relPitch = pitch

        guard now >= cooldownUntil else {
            dwellProgress = 0
            return
        }

        // Row 1 (upper look): Seek bar (-28°..+28°); Row 2 (lower look): 6 buttons.
        let inSeekRow = (duration > 1) && (pitch > -28.5 && pitch <= -14.0) && (abs(relYaw) <= 28.0)
        if inSeekRow {
            let frac = Double(min(max((relYaw + 28.0) / 56.0, 0.0), 1.0))
            hoveredAction = nil
            if let prev = hoveredSeekFraction, abs(prev - frac) <= 0.06 {
                let next = dwellProgress + CGFloat(sampleInterval / dwellDuration)
                if next >= 1.0 {
                    let targetSec = frac * duration
                    dwellProgress = 0
                    hoveredSeekFraction = nil
                    cooldownUntil = now.addingTimeInterval(1.2)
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
            return
        }

        hoveredSeekFraction = nil
        let matched = GazeAction.allCases.first { abs(relYaw - $0.targetYaw) <= 4.8 }
        if let matched {
            if hoveredAction == matched {
                let next = dwellProgress + CGFloat(sampleInterval / dwellDuration)
                if next >= 1.0 {
                    dwellProgress = 0
                    hoveredAction = nil
                    cooldownUntil = now.addingTimeInterval(1.2)
                    UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                    onAction(matched)
                } else {
                    dwellProgress = next
                }
            } else {
                hoveredAction = matched
                dwellProgress = 0.05
            }
        } else {
            hoveredAction = nil
            dwellProgress = 0
        }
    }

    private func formatTime(_ seconds: Double) -> String {
        guard seconds.isFinite && seconds >= 0 else { return "00:00" }
        let total = Int(seconds)
        return String(format: "%02d:%02d", total / 60, total % 60)
    }
}
