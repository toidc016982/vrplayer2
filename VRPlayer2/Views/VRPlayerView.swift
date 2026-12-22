import SwiftUI
import UIKit

/// Fullscreen Metal VR player with auto-hiding HUD, 5s headset countdown, and live optical tuning.
struct VRPlayerView: View {
    @ObservedObject var settingsStore: VROpticalSettingsStore
    @ObservedObject var historyStore: VideoHistoryStore
    @ObservedObject var motionTracker: MotionTracker
    @ObservedObject var videoEngine: HybridVRVideoEngine

    @Binding var activeHistoryItem: VideoHistoryItem?
    let autoStereoTrigger: Int
    let startInVRMode: Bool
    let onClose: () -> Void

    @State private var isStereo: Bool = false
    @State private var showHUD: Bool = true
    @State private var showSettings: Bool = false
    @State private var hudHideWorkItem: DispatchWorkItem?

    @State private var isSeeking: Bool = false
    @State private var seekSliderValue: Double = 0
    @State private var currentVideoFPS: Int = 0

    @State private var countdownRemaining: Int = 0
    @State private var countdownTimer: Timer?

    @State private var toastMessage: String?
    @State private var toastWorkItem: DispatchWorkItem?
    @State private var remoteControl = RemoteControlManager()

    var body: some View {
        ZStack {
            VRMetalView(
                motionTracker: motionTracker,
                videoEngine: videoEngine,
                isStereo: isStereo,
                opticalSettings: settingsStore.settings,
                autoStereoTrigger: autoStereoTrigger,
                onSingleTap: toggleHUD,
                onDoubleTap: handleDoubleTap,
                onPinchFOV: handlePinchFOV,
                onRecenterKey: {
                    motionTracker.recenter(includePitch: true)
                    showToast("Đã đặt lại góc nhìn 3D")
                },
                onVideoFPSUpdate: { fps in
                    currentVideoFPS = fps
                },
                onAutoDetectedProjection: { detected in
                    settingsStore.settings.projection = detected
                    if let item = activeHistoryItem {
                        historyStore.updateProgress(
                            id: item.id,
                            position: videoEngine.currentTime,
                            duration: videoEngine.duration,
                            projection: detected
                        )
                    }
                    showToast("Tự nhận diện: \(detected.shortBadge)")
                }
            )
            .ignoresSafeArea()

            // VR Gaze (eye-look) overlay when inside headset
            if isStereo && settingsStore.settings.gazeEnabled && !showHUD && countdownRemaining == 0 {
                VRGazeOverlay(
                    motionTracker: motionTracker,
                    ipdShift: settingsStore.settings.ipdShift,
                    isPlaying: videoEngine.isPlaying,
                    duration: videoEngine.duration,
                    currentTime: videoEngine.currentTime,
                    projectionBadge: settingsStore.settings.projection.shortBadge,
                    onAction: handleGazeAction,
                    onSeek: { sec in
                        videoEngine.seek(to: sec)
                        updateNowPlaying()
                        showToast("Tua đến \(formatTime(sec))")
                    }
                )
                .ignoresSafeArea()
            }

            // Center Play button when video is loaded and paused
            if videoEngine.hasVideo && !videoEngine.isPlaying && countdownRemaining == 0 {
                Button {
                    videoEngine.play()
                    scheduleHUDAutoHide()
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "play.fill")
                        Text("Phát video")
                    }
                    .font(.headline)
                    .padding(.horizontal, 22)
                    .padding(.vertical, 13)
                    .background(LinearGradient(colors: [.cyan, .blue], startPoint: .topLeading, endPoint: .bottomTrailing))
                    .foregroundColor(.white)
                    .clipShape(Capsule())
                    .shadow(color: .black.opacity(0.6), radius: 14, y: 6)
                }
            }

            // HUD Overlay
            if showHUD && countdownRemaining == 0 {
                VStack(spacing: 0) {
                    topHUDBar
                    Spacer()
                    if videoEngine.hasVideo {
                        bottomHUDBar
                    }
                }
                .transition(.opacity)
            }

            // Live Optical Settings Drawer
            if showSettings && countdownRemaining == 0 {
                HStack {
                    Spacer()
                    OpticalSettingsSheet(settingsStore: settingsStore) {
                        showSettings = false
                        scheduleHUDAutoHide()
                    }
                    .padding(.vertical, 54)
                    .padding(.trailing, 12)
                }
                .transition(.move(edge: .trailing).combined(with: .opacity))
            }

            // 5-second countdown overlay for placing phone into VR headset
            if countdownRemaining > 0 {
                countdownOverlay
            }

            // Error banner or Toast notification
            if let error = videoEngine.errorMessage {
                errorBanner(error)
            } else if let toastMessage {
                VStack {
                    Text(toastMessage)
                        .font(.caption.weight(.semibold))
                        .foregroundColor(.white)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(.ultraThinMaterial)
                        .background(Color.black.opacity(0.6))
                        .clipShape(Capsule())
                        .padding(.top, 58)
                    Spacer()
                }
                .allowsHitTesting(false)
            }
        }
        .statusBarHidden(true)
        .persistentSystemOverlays(.hidden)
        .onAppear {
            UIApplication.shared.isIdleTimerDisabled = true
            configureRemoteControl()
            if startInVRMode {
                enableVRMode(true)
            } else {
                scheduleHUDAutoHide()
            }
        }
        .onDisappear {
            UIApplication.shared.isIdleTimerDisabled = false
            remoteControl.stop()
            cancelCountdown()
            hudHideWorkItem?.cancel()
            OrientationManager.setLandscapeLocked(false)
        }
        .onChange(of: videoEngine.currentTime) { newTime in
            if !isSeeking && videoEngine.duration > 0 {
                seekSliderValue = newTime
            }
        }
        .onChange(of: videoEngine.isPlaying) { _ in
            updateNowPlaying()
        }
        .onChange(of: videoEngine.duration) { _ in
            updateNowPlaying()
        }
        .onChange(of: videoEngine.playbackRate) { _ in
            updateNowPlaying()
        }
        .onChange(of: settingsStore.settings.lockLandscapeInVR) { locked in
            if isStereo {
                OrientationManager.setLandscapeLocked(locked)
            }
        }
    }

    private var topHUDBar: some View {
        HStack(spacing: 8) {
            Button(action: onClose) {
                HStack(spacing: 4) {
                    Image(systemName: "chevron.left")
                    Text("Thư viện")
                }
                .font(.caption.weight(.semibold))
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(Color.white.opacity(0.14))
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .foregroundColor(.white)
            }

            VStack(alignment: .leading, spacing: 1) {
                Text(videoEngine.hasVideo ? videoEngine.currentTitle : "Lưới cân chỉnh 360°")
                    .font(.caption.weight(.medium))
                    .lineLimit(1)
                    .foregroundColor(.white.opacity(0.9))
                if videoEngine.hasVideo {
                    Text(currentVideoFPS > 0 ? "\(videoEngine.activeBackendName) • \(currentVideoFPS) fps" : videoEngine.activeBackendName)
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundColor(.cyan.opacity(0.9))
                }
            }

            Spacer()

            HStack(spacing: 6) {
                hudButton(title: settingsStore.settings.projection.shortBadge, icon: "view.3d") {
                    cycleProjectionMode()
                    scheduleHUDAutoHide()
                }

                hudToggleButton(
                    title: "Kính VR",
                    icon: "eyeglasses",
                    active: isStereo
                ) {
                    enableVRMode(!isStereo)
                    scheduleHUDAutoHide()
                }

                hudToggleButton(
                    title: "Gyro",
                    icon: "gyroscope",
                    active: motionTracker.gyroEnabled
                ) {
                    motionTracker.setGyroEnabled(!motionTracker.gyroEnabled)
                    showToast(motionTracker.gyroEnabled ? "Đã bật cảm biến Gyro" : "Đã tắt Gyro (vuốt tay để xoay)")
                    scheduleHUDAutoHide()
                }

                hudButton(title: "Đặt lại", icon: "scope") {
                    motionTracker.recenter(includePitch: false)
                    showToast("Đã đặt lại hướng nhìn ngang")
                    scheduleHUDAutoHide()
                }

                hudButton(title: "Nằm", icon: "bed.double.fill") {
                    motionTracker.recenter(includePitch: true)
                    showToast("Đã căn tâm 3D (tư thế nằm)")
                    scheduleHUDAutoHide()
                }

                hudToggleButton(
                    title: "Kính",
                    icon: "slider.horizontal.3",
                    active: showSettings
                ) {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        showSettings.toggle()
                    }
                    if showSettings {
                        hudHideWorkItem?.cancel()
                    } else {
                        scheduleHUDAutoHide()
                    }
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.ultraThinMaterial)
        .background(Color.black.opacity(0.45))
    }

    private var bottomHUDBar: some View {
        VStack(spacing: 6) {
            HStack(spacing: 8) {
                Button {
                    videoEngine.togglePlayPause()
                    scheduleHUDAutoHide()
                } label: {
                    Image(systemName: videoEngine.isPlaying ? "pause.fill" : "play.fill")
                        .font(.subheadline.bold())
                        .frame(width: 34, height: 34)
                        .background(Color.cyan.opacity(0.85))
                        .foregroundColor(.white)
                        .clipShape(Circle())
                }

                Button {
                    videoEngine.skip(by: -10)
                    updateNowPlaying()
                    scheduleHUDAutoHide()
                } label: {
                    Image(systemName: "gobackward.10")
                        .font(.subheadline)
                        .foregroundColor(.white)
                        .frame(width: 30, height: 30)
                }

                Button {
                    videoEngine.skip(by: 10)
                    updateNowPlaying()
                    scheduleHUDAutoHide()
                } label: {
                    Image(systemName: "goforward.10")
                        .font(.subheadline)
                        .foregroundColor(.white)
                        .frame(width: 30, height: 30)
                }

                Button {
                    startFiveSecondCountdown()
                } label: {
                    Text("⏱ 5s")
                        .font(.caption.weight(.bold))
                        .padding(.horizontal, 9)
                        .padding(.vertical, 6)
                        .background(Color.white.opacity(0.14))
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                        .foregroundColor(.cyan)
                }

                Slider(
                    value: $seekSliderValue,
                    in: 0...max(1, videoEngine.duration),
                    onEditingChanged: { editing in
                        isSeeking = editing
                        if !editing {
                            videoEngine.seek(to: seekSliderValue)
                            updateNowPlaying()
                            scheduleHUDAutoHide()
                        } else {
                            hudHideWorkItem?.cancel()
                        }
                    }
                )
                .tint(.cyan)

                Text("\(formatTime(isSeeking ? seekSliderValue : videoEngine.currentTime)) / \(formatTime(videoEngine.duration))")
                    .font(.caption2.monospacedDigit())
                    .foregroundColor(.white.opacity(0.9))

                Button {
                    videoEngine.cyclePlaybackRate()
                    showToast(String(format: "Tốc độ: %.2gx", videoEngine.playbackRate))
                    scheduleHUDAutoHide()
                } label: {
                    Text(String(format: "%.2gx", videoEngine.playbackRate))
                        .font(.caption.monospacedDigit().weight(.semibold))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 5)
                        .background(Color.white.opacity(0.14))
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                        .foregroundColor(.white)
                }

                Button {
                    videoEngine.isLooping.toggle()
                    showToast(videoEngine.isLooping ? "Lặp lại: Bật" : "Lặp lại: Tắt")
                    scheduleHUDAutoHide()
                } label: {
                    Image(systemName: "repeat")
                        .font(.caption.bold())
                        .padding(7)
                        .background(videoEngine.isLooping ? Color.cyan.opacity(0.28) : Color.white.opacity(0.12))
                        .clipShape(Circle())
                        .foregroundColor(videoEngine.isLooping ? .cyan : .white)
                }

                Button {
                    videoEngine.isMuted.toggle()
                    scheduleHUDAutoHide()
                } label: {
                    Image(systemName: videoEngine.isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                        .font(.caption.bold())
                        .padding(7)
                        .background(videoEngine.isMuted ? Color.red.opacity(0.3) : Color.white.opacity(0.12))
                        .clipShape(Circle())
                        .foregroundColor(.white)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.ultraThinMaterial)
        .background(Color.black.opacity(0.45))
    }

    private var countdownOverlay: some View {
        ZStack {
            Color.black.opacity(0.72).ignoresSafeArea()
            VStack(spacing: 14) {
                Text("Lắp iPhone vào kính VR…")
                    .font(.headline)
                    .foregroundColor(.white.opacity(0.9))
                Text("\(countdownRemaining)")
                    .font(.system(size: 76, weight: .heavy, design: .rounded))
                    .foregroundColor(.cyan)
                Button("Hủy") {
                    cancelCountdown()
                }
                .font(.subheadline.weight(.semibold))
                .padding(.horizontal, 24)
                .padding(.vertical, 10)
                .background(Color.white.opacity(0.16))
                .clipShape(Capsule())
                .foregroundColor(.white)
            }
            .padding(28)
            .background(.ultraThinMaterial)
            .clipShape(RoundedRectangle(cornerRadius: 22))
        }
    }

    private func errorBanner(_ message: String) -> some View {
        VStack(spacing: 12) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.largeTitle)
                .foregroundColor(.yellow)
            Text(message)
                .font(.subheadline)
                .multilineTextAlignment(.center)
                .foregroundColor(.white)
            Button("Quay lại thư viện", action: onClose)
                .font(.subheadline.weight(.semibold))
                .padding(.horizontal, 18)
                .padding(.vertical, 9)
                .background(Color.cyan)
                .foregroundColor(.black)
                .clipShape(Capsule())
        }
        .padding(22)
        .frame(maxWidth: 400)
        .background(Color.black.opacity(0.88))
        .clipShape(RoundedRectangle(cornerRadius: 18))
        .overlay(RoundedRectangle(cornerRadius: 18).stroke(Color.red.opacity(0.6), lineWidth: 1))
    }

    private func hudButton(title: String, icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: icon)
                Text(title)
            }
            .font(.caption.weight(.semibold))
            .padding(.horizontal, 9)
            .padding(.vertical, 7)
            .background(Color.white.opacity(0.14))
            .clipShape(RoundedRectangle(cornerRadius: 10))
            .foregroundColor(.white)
        }
    }

    private func hudToggleButton(title: String, icon: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: icon)
                Text(title)
            }
            .font(.caption.weight(.semibold))
            .padding(.horizontal, 9)
            .padding(.vertical, 7)
            .background(active ? Color.cyan.opacity(0.28) : Color.white.opacity(0.14))
            .overlay(
                RoundedRectangle(cornerRadius: 10)
                    .stroke(active ? Color.cyan : Color.clear, lineWidth: 1)
            )
            .clipShape(RoundedRectangle(cornerRadius: 10))
            .foregroundColor(active ? .cyan : .white)
        }
    }

    private func enableVRMode(_ enable: Bool) {
        isStereo = enable
        if enable {
            motionTracker.startGyro()
            if settingsStore.settings.lockLandscapeInVR {
                OrientationManager.setLandscapeLocked(true)
            }
            showToast("Chế độ Kính VR: Đã bật")
        } else {
            OrientationManager.setLandscapeLocked(false)
            showToast("Chế độ Kính VR: Đã tắt")
        }
    }

    private func startFiveSecondCountdown() {
        cancelCountdown()
        videoEngine.pause()
        enableVRMode(true)
        countdownRemaining = 5

        countdownTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { timer in
            if countdownRemaining <= 1 {
                timer.invalidate()
                countdownTimer = nil
                countdownRemaining = 0
                motionTracker.recenter()
                showHUD = false
                showSettings = false
                videoEngine.play()
            } else {
                countdownRemaining -= 1
            }
        }
    }

    private func cancelCountdown() {
        countdownTimer?.invalidate()
        countdownTimer = nil
        countdownRemaining = 0
    }

    private func toggleHUD() {
        withAnimation(.easeInOut(duration: 0.2)) {
            showHUD.toggle()
            if !showHUD {
                showSettings = false
            }
        }
        if showHUD {
            scheduleHUDAutoHide()
        } else {
            hudHideWorkItem?.cancel()
        }
    }

    private func handleDoubleTap() {
        guard videoEngine.hasVideo else { return }
        videoEngine.togglePlayPause()
        showToast(videoEngine.isPlaying ? "Đang phát" : "Tạm dừng")
    }

    private func handlePinchFOV(_ scale: Float) {
        let updated = settingsStore.settings.fovDegrees / scale
        settingsStore.settings.fovDegrees = min(max(updated, 60), 120)
    }

    private func scheduleHUDAutoHide() {
        hudHideWorkItem?.cancel()
        guard !showSettings else { return }
        let work = DispatchWorkItem {
            if videoEngine.isPlaying || isStereo {
                withAnimation(.easeInOut(duration: 0.25)) {
                    showHUD = false
                }
            }
        }
        hudHideWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 4.0, execute: work)
    }

    private func showToast(_ msg: String) {
        toastWorkItem?.cancel()
        toastMessage = msg
        let work = DispatchWorkItem {
            toastMessage = nil
        }
        toastWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5, execute: work)
    }

    private func configureRemoteControl() {
        remoteControl.onPlay = { videoEngine.play() }
        remoteControl.onPause = { videoEngine.pause() }
        remoteControl.onTogglePlayPause = { videoEngine.togglePlayPause() }
        remoteControl.onSkipForward = { videoEngine.skip(by: 10) }
        remoteControl.onSkipBackward = { videoEngine.skip(by: -10) }
        remoteControl.onSeek = { sec in videoEngine.seek(to: sec) }
        remoteControl.start()
        updateNowPlaying()
    }

    private func updateNowPlaying() {
        guard videoEngine.hasVideo else { return }
        remoteControl.updateNowPlaying(
            title: videoEngine.currentTitle,
            duration: videoEngine.duration,
            currentTime: videoEngine.currentTime,
            isPlaying: videoEngine.isPlaying,
            rate: videoEngine.playbackRate
        )
    }

    private func handleGazeAction(_ action: VRGazeOverlay.GazeAction) {
        switch action {
        case .skipBack:
            videoEngine.skip(by: -10)
            showToast("Tua lùi 10s")
        case .playPause:
            videoEngine.togglePlayPause()
            showToast(videoEngine.isPlaying ? "Đang phát" : "Tạm dừng")
        case .skipForward:
            videoEngine.skip(by: 10)
            showToast("Tua tới 10s")
        case .recenter:
            motionTracker.recenter(includePitch: true)
            showToast("Đã đặt lại tâm 3D")
        case .cycleProjection:
            cycleProjectionMode()
        case .exitLibrary:
            onClose()
        }
    }

    private func cycleProjectionMode() {
        let all = VRProjectionMode.allCases
        if let idx = all.firstIndex(of: settingsStore.settings.projection) {
            let next = all[(idx + 1) % all.count]
            settingsStore.settings.projection = next
            showToast("Chiếu: \(next.shortBadge)")
        }
    }

    private func formatTime(_ seconds: Double) -> String {
        guard seconds.isFinite && seconds >= 0 else { return "00:00" }
        let total = Int(seconds)
        let m = total / 60
        let s = total % 60
        return String(format: "%02d:%02d", m, s)
    }
}
