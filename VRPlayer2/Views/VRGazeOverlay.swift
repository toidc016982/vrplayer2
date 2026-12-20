import SwiftUI
import UIKit

/// Stereo eye-look (Gaze) reticle and downward-looking 5-button VR dock with 1.6s dwell activation.
struct VRGazeOverlay: View {
    enum GazeAction: Int, CaseIterable {
        case skipBack = 0
        case playPause = 1
        case skipForward = 2
        case recenter = 3
        case cycleProjection = 4

        var targetYaw: Float {
            switch self {
            case .skipBack: return -26
            case .playPause: return -13
            case .skipForward: return 0
            case .recenter: return 13
            case .cycleProjection: return 26
            }
        }

        var label: String {
            switch self {
            case .skipBack: return "-10s"
            case .playPause: return "Phát/Dừng"
            case .skipForward: return "+10s"
            case .recenter: return "Đặt lại"
            case .cycleProjection: return "180/360"
            }
        }

        func icon(isPlaying: Bool) -> String {
            switch self {
            case .skipBack: return "gobackward.10"
            case .playPause: return isPlaying ? "pause.fill" : "play.fill"
            case .skipForward: return "goforward.10"
            case .recenter: return "scope"
            case .cycleProjection: return "view.3d"
            }
        }
    }

    let motionTracker: MotionTracker
    let ipdShift: Float
    let isPlaying: Bool
    let projectionBadge: String
    let onAction: (GazeAction) -> Void

    @State private var dockVisible: Bool = false
    @State private var hoveredAction: GazeAction?
    @State private var dwellProgress: CGFloat = 0
    @State private var cooldownUntil: Date = .distantPast

    private let dwellDuration: TimeInterval = 1.6
    private let sampleInterval: TimeInterval = 0.05
    private let timer = Timer.publish(every: 0.05, on: .main, in: .common).autoconnect()

    var body: some View {
        GeometryReader { geo in
            let eyeWidth = geo.size.width * 0.5
            let ipdOffsetPx = CGFloat(ipdShift) * eyeWidth * 0.5

            HStack(spacing: 0) {
                eyeLayer(eyeWidth: eyeWidth, height: geo.size.height, ipdOffsetPx: -ipdOffsetPx)
                eyeLayer(eyeWidth: eyeWidth, height: geo.size.height, ipdOffsetPx: ipdOffsetPx)
            }
        }
        .allowsHitTesting(false)
        .onReceive(timer) { _ in
            updateGazeState()
        }
    }

    @ViewBuilder
    private func eyeLayer(eyeWidth: CGFloat, height: CGFloat, ipdOffsetPx: CGFloat) -> some View {
        ZStack {
            // Center gaze reticle
            ZStack {
                Circle()
                    .fill(Color.white.opacity(dockVisible ? 0.9 : 0.35))
                    .frame(width: dockVisible ? 7 : 4, height: dockVisible ? 7 : 4)

                if hoveredAction != nil && dwellProgress > 0 {
                    Circle()
                        .trim(from: 0, to: dwellProgress)
                        .stroke(Color.cyan, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                        .frame(width: 24, height: 24)
                        .rotationEffect(.degrees(-90))
                }
            }
            .offset(x: ipdOffsetPx)

            // Downward-looking VR dock
            if dockVisible {
                VStack {
                    Spacer()
                    HStack(spacing: 6) {
                        ForEach(GazeAction.allCases, id: \.rawValue) { action in
                            let isHovered = (hoveredAction == action)
                            VStack(spacing: 3) {
                                Image(systemName: action.icon(isPlaying: isPlaying))
                                    .font(.caption.bold())
                                Text(action == .cycleProjection ? projectionBadge : action.label)
                                    .font(.system(size: 8, weight: .semibold))
                                    .lineLimit(1)
                            }
                            .frame(width: min(46, eyeWidth * 0.165), height: 40)
                            .background(isHovered ? Color.cyan.opacity(0.42) : Color.black.opacity(0.72))
                            .overlay(
                                RoundedRectangle(cornerRadius: 8)
                                    .stroke(isHovered ? Color.cyan : Color.white.opacity(0.22), lineWidth: isHovered ? 1.5 : 1)
                            )
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                            .foregroundColor(.white)
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 6)
                    .background(Color.black.opacity(0.45))
                    .clipShape(RoundedRectangle(cornerRadius: 12))
                    .offset(x: ipdOffsetPx)
                    .padding(.bottom, max(22, height * 0.10))
                }
                .transition(.opacity)
            }
        }
        .frame(width: eyeWidth, height: height)
        .clipped()
    }

    private func updateGazeState() {
        let now = Date()
        let (yaw, pitch) = motionTracker.currentLookAngles()

        // Hysteresis prevents flicker at the threshold angle.
        let shouldShow = dockVisible ? (pitch < -15) : (pitch < -22)
        if shouldShow != dockVisible {
            withAnimation(.easeInOut(duration: 0.18)) {
                dockVisible = shouldShow
            }
            if !shouldShow {
                hoveredAction = nil
                dwellProgress = 0
                return
            }
        }

        guard dockVisible, now >= cooldownUntil else {
            dwellProgress = 0
            return
        }

        let matched = GazeAction.allCases.first { abs(yaw - $0.targetYaw) <= 6.0 }
        if let matched {
            if hoveredAction == matched {
                let next = dwellProgress + CGFloat(sampleInterval / dwellDuration)
                if next >= 1.0 {
                    dwellProgress = 0
                    hoveredAction = nil
                    cooldownUntil = now.addingTimeInterval(1.2)
                    let generator = UIImpactFeedbackGenerator(style: .medium)
                    generator.impactOccurred()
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
}
