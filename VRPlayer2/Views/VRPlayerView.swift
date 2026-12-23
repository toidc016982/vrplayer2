import SwiftUI
import UIKit

/// Fullscreen Metal VR player with auto-hiding responsive HUD, headset-button centered Gaze bar, and live optical tuning.
struct VRPlayerView: View {
    @Environment(\.scenePhase) private var scenePhase

    @ObservedObject var settingsStore: VROpticalSettingsStore
    @ObservedObject var historyStore: VideoHistoryStore
    @ObservedObject var motionTracker: MotionTracker
    @ObservedObject var videoEngine: HybridVRVideoEngine

    @Binding var activeHistoryItem: VideoHistoryItem?
    let videoSessionID: UUID
    let shouldAutoDetectStereo: Bool
    let startInVRMode: Bool
    let onClose: () -> Void

    @State private var redetectRequestID = UUID()
    @State private var cacheResetID = UUID()
    @State private var isStereo: Bool = false
    @State private var isGazeMenuVisible: Bool = false
    @State private var showHUD: Bool = true
    @State private var showSettings: Bool = false
    @State private var hudHideWorkItem: DispatchWorkItem?

    @State private var isSceneActive: Bool = true
    @State private var wasGyroEnabledBeforeBackground: Bool = false

    @State private var isSeeking: Bool = false
    @State private var seekSliderValue: Double = 0
    @State private var currentVideoFPS: Int = 0

    @State private var countdownRemaining: Int = 0
    @State private var countdownTimer: Timer?

    @State private var toastMessage: String?
    @State private var toastWorkItem: DispatchWorkItem?
    @State private var remoteControl = RemoteControlManager()
    @StateObject private var volumeController = SystemVolumeController()

    var body: some View {
        ZStack {
            // Hidden MPVolumeView bridge for reliable system/Bluetooth volume control from Gaze menu.
            SystemVolumeBridge(controller: volumeController)
                .frame(width: 1, height: 1)
                .allowsHitTesting(false)
                .accessibilityHidden(true)

            VRMetalView(
                motionTracker: motionTracker,
                videoEngine: videoEngine,
                isStereo: isStereo,
                opticalSettings: settingsStore.settings,
                videoSessionID: videoSessionID,
                shouldAutoDetectStereo: shouldAutoDetectStereo,
                redetectRequestID: redetectRequestID,
                cacheResetID: cacheResetID,
                isPausedByLifecycle: !isSceneActive,
                onSingleTap: handleSingleTap,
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
                },
                onAutoDetectNoResult: {
                    showToast("Khung hình quá tối — hãy phát hoặc tua sang cảnh sáng hơn rồi thử lại")
                }
            )
            .ignoresSafeArea()

            // Centered stereo Gaze bar mounted only while open (zero 20Hz timer overhead when hidden).
            if isStereo && settingsStore.settings.gazeEnabled && isGazeMenuVisible && !showHUD && countdownRemaining == 0 {
                VRGazeOverlay(
                    motionTracker: motionTracker,
                    ipdShift: settingsStore.settings.ipdShift,
                    isPlaying: videoEngine.isPlaying,
                    duration: videoEngine.duration,
                    currentTime: videoEngine.currentTime,
                    onAction: handleGazeAction,
                    onSeek: { sec in
                        videoEngine.seek(to: sec)
                        updateNowPlaying()
                        showToast("Tua đến \(formatTime(sec))")
                    }
                )
                .ignoresSafeArea()
                .transition(.opacity)
            }

            // Center Play button when video is loaded and paused (hidden inside headset when HUD is closed).
            if videoEngine.hasVideo && !videoEngine.isPlaying && countdownRemaining == 0 && (!isStereo || showHUD) {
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
                GeometryReader { geo in
                    let isCompactWidth = geo.size.width < 560
                    VStack(spacing: 0) {
                        topHUDBar
                        Spacer()
                        if videoEngine.hasVideo {
                            bottomHUDBar(isCompact: isCompactWidth)
                        }
                    }
                }
                .transition(.opacity)
            }

            // Live Optical Settings Drawer
            if showSettings && countdownRemaining == 0 {
                HStack {
                    Spacer()
                    OpticalSettingsSheet(
                        settingsStore: settingsStore,
                        backendName: videoEngine.activeBackendName,
                        codecInfo: videoEngine.videoCodecInfo,
                        resolution: videoEngine.videoResolution,
                        currentFPS: currentVideoFPS,
                        hasVideo: videoEngine.hasVideo,
                        onRedetectProjection: {
                            redetectRequestID = UUID()
                            showToast("Đang nhận diện lại định dạng video...")
                        },
                        onClose: {
                            showSettings = false
                            scheduleHUDAutoHide()
                        }
                    )
                    .padding(.vertical, 54)
                    .padding(.trailing, 12)
                }
                .transition(.move(edge: .trailing).combined(with: .opacity))
            }

            // 5-second countdown overlay for placing phone into VR headset
            if countdownRemaining > 0 {
                countdownOverlay
            }

            // Error banner or Toast notification (duplicated per eye in VR stereo mode)
            if let error = videoEngine.errorMessage {
                stereoAwareOverlay(isStereo: isStereo) {
                    errorBanner(error)
                }
            } else if let toastMessage {
                stereoAwareOverlay(isStereo: isStereo) {
                    VStack {
                        Text(toastMessage)
                            .font(.caption.weight(.semibold))
                            .foregroundColor(.white)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .background(.ultraThinMaterial)
                            .background(Color.black.opacity(0.62))
                            .clipShape(Capsule())
                            .padding(.top, isStereo ? 44 : 58)
                        Spacer()
                    }
                }
                .allowsHitTesting(false)
            }
        }
        .statusBarHidden(true)
        .persistentSystemOverlays(.hidden)
        .onAppear {
            UIApplication.shared.isIdleTimerDisabled = true
            isSceneActive = (scenePhase == .active)
            videoEngine.setBackendPreference(settingsStore.settings.backendPreference, reloadIfNeeded: false)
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
        .onChange(of: scenePhase) { phase in
            handleScenePhaseChange(phase)
        }
        .onChange(of: videoEngine.currentTime) { newTime in
            if !isSeeking && videoEngine.duration > 0 {
                seekSliderValue = newTime
            }
        }
        .onChange(of: videoEngine.isPlaying) { playing in
            if !playing {
                currentVideoFPS = 0
            }
            updateNowPlaying()
        }
        .onChange(of: videoEngine.hasVideo) { hasVideo in
            if !hasVideo {
                currentVideoFPS = 0
            }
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
        .onChange(of: settingsStore.settings.backendPreference) { pref in
            currentVideoFPS = 0
            cacheResetID = UUID()
            videoEngine.setBackendPreference(pref, reloadIfNeeded: true)
            showToast("Bộ giải mã: \(pref.title)")
        }
    }

    @ViewBuilder
    private func stereoAwareOverlay<Content: View>(isStereo: Bool, @ViewBuilder content: () -> Content) -> some View {
        let overlay = content()
        if isStereo {
            GeometryReader { geo in
                let eyeWidth = geo.size.width * 0.5
                let ipdOffsetPx = CGFloat(settingsStore.settings.ipdShift) * eyeWidth * 0.5
                HStack(spacing: 0) {
                    overlay
                        .frame(width: eyeWidth, height: geo.size.height)
                        .offset(x: ipdOffsetPx)
                        .clipped()
                    overlay
                        .frame(width: eyeWidth, height: geo.size.height)
                        .offset(x: -ipdOffsetPx)
                        .clipped()
                }
            }
            .ignoresSafeArea()
        } else {
            overlay
        }
    }

    private var diagnosticSubtitle: String {
        var parts: [String] = [videoEngine.activeBackendName]
        if !videoEngine.videoCodecInfo.isEmpty {
            parts.append(videoEngine.videoCodecInfo)
        }
        if videoEngine.videoResolution.width > 0 && videoEngine.videoResolution.height > 0 {
            parts.append("\(Int(videoEngine.videoResolution.width))×\(Int(videoEngine.videoResolution.height))")
        }
        if currentVideoFPS > 0 {
            parts.append("\(currentVideoFPS) fps")
        }
        return parts.joined(separator: " • ")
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
                    .foregroundColor(.white.opacity(0.92))
                if videoEngine.hasVideo {
                    Text(diagnosticSubtitle)
                        .font(.system(size: 9, weight: .semibold).monospacedDigit())
                        .lineLimit(1)
                        .foregroundColor(.cyan.opacity(0.9))
                }
            }
            .frame(minWidth: 72, alignment: .leading)

            Spacer(minLength: 4)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    hudToggleButton(
                        title: isStereo ? "Kính VR" : "Xem thường",
                        icon: isStereo ? "eyeglasses" : "rectangle",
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
                        title: "Cài đặt",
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
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.ultraThinMaterial)
        .background(Color.black.opacity(0.45))
    }

    @ViewBuilder
    private func bottomHUDBar(isCompact: Bool) -> some View {
        VStack(spacing: 6) {
            if isCompact {
                HStack(spacing: 8) {
                    seekSlider
                    timeLabel
                }
                HStack(spacing: 10) {
                    playPauseButton
                    skipBackButton
                    skipForwardButton
                    countdownButton
                    Spacer(minLength: 4)
                    rateButton
                    loopButton
                    muteButton
                }
            } else {
                HStack(spacing: 8) {
                    playPauseButton
                    skipBackButton
                    skipForwardButton
                    countdownButton
                    seekSlider
                    timeLabel
                    rateButton
                    loopButton
                    muteButton
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.ultraThinMaterial)
        .background(Color.black.opacity(0.45))
    }

    private var playPauseButton: some View {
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
    }

    private var skipBackButton: some View {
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
    }

    private var skipForwardButton: some View {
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
    }

    private var countdownButton: some View {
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
    }

    private var seekSlider: some View {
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
    }

    private var timeLabel: some View {
        Text("\(formatTime(isSeeking ? seekSliderValue : videoEngine.currentTime)) / \(formatTime(videoEngine.duration))")
            .font(.caption2.monospacedDigit())
            .foregroundColor(.white.opacity(0.9))
            .fixedSize()
    }

    private var rateButton: some View {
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
    }

    private var loopButton: some View {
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
    }

    private var muteButton: some View {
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
        .frame(maxWidth: isStereo ? 260 : 400)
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
            .fixedSize()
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
            .fixedSize()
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

    private func handleScenePhaseChange(_ phase: ScenePhase) {
        switch phase {
        case .active:
            isSceneActive = true
            if wasGyroEnabledBeforeBackground || isStereo {
                motionTracker.startGyro()
                wasGyroEnabledBeforeBackground = false
            }
        case .inactive, .background:
            cancelCountdown()
            if isSceneActive {
                isSceneActive = false
                wasGyroEnabledBeforeBackground = motionTracker.gyroEnabled
                if let item = activeHistoryItem, videoEngine.hasVideo {
                    historyStore.updateProgress(
                        id: item.id,
                        position: videoEngine.currentTime,
                        duration: videoEngine.duration,
                        projection: settingsStore.settings.projection
                    )
                }
                if videoEngine.isPlaying {
                    videoEngine.pause()
                }
                motionTracker.stopGyro()
            }
        @unknown default:
            break
        }
    }

    private func enableVRMode(_ enable: Bool) {
        isStereo = enable
        isGazeMenuVisible = false
        if enable {
            motionTracker.startGyro()
            if settingsStore.settings.lockLandscapeInVR {
                OrientationManager.setLandscapeLocked(true)
            }
            showToast("Kính VR: Nhấn mép trên-giữa mở menu • Chạm nửa dưới mở HUD")
        } else {
            OrientationManager.setLandscapeLocked(false)
            showToast("Chế độ Xem thường: Đã bật")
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
                isGazeMenuVisible = false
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

    private func handleSingleTap(location: CGPoint, in size: CGSize) {
        if isStereo && settingsStore.settings.gazeEnabled && VRMetalView.isHeadsetButtonTap(location: location, in: size) {
            // Chinese VR headset top-center mechanical plunger toggles centered Gaze bar on/off.
            withAnimation(.easeInOut(duration: 0.16)) {
                showHUD = false
                showSettings = false
                isGazeMenuVisible.toggle()
            }
            hudHideWorkItem?.cancel()
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            return
        }
        toggleHUD()
    }

    private func toggleHUD() {
        withAnimation(.easeInOut(duration: 0.2)) {
            showHUD.toggle()
            if showHUD {
                isGazeMenuVisible = false
            } else {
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
            updateNowPlaying()
            showToast("Tua lùi 10s")
        case .playPause:
            videoEngine.togglePlayPause()
            updateNowPlaying()
            showToast(videoEngine.isPlaying ? "Đang phát" : "Tạm dừng")
        case .skipForward:
            videoEngine.skip(by: 10)
            updateNowPlaying()
            showToast("Tua tới 10s")
        case .volumeDown:
            let newVol = volumeController.adjustVolume(by: -0.15)
            showToast("Âm lượng: \(Int(round(newVol * 100)))%")
        case .volumeUp:
            if videoEngine.isMuted {
                videoEngine.isMuted = false
            }
            let newVol = volumeController.adjustVolume(by: 0.15)
            showToast("Âm lượng: \(Int(round(newVol * 100)))%")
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
