import SwiftUI

@main
struct VRPlayer2App: App {
    @UIApplicationDelegateAdaptor(VRAppDelegate.self) private var appDelegate

    @StateObject private var settingsStore = VROpticalSettingsStore()
    @StateObject private var historyStore = VideoHistoryStore()
    @StateObject private var motionTracker = MotionTracker()
    @StateObject private var videoEngine = HybridVRVideoEngine()

    @State private var isPlayerPresented = false
    @State private var activeHistoryItem: VideoHistoryItem?
    @State private var autoStereoTrigger = 0
    @State private var startInVRMode = false

    var body: some Scene {
        WindowGroup {
            Group {
                if isPlayerPresented {
                    VRPlayerView(
                        settingsStore: settingsStore,
                        historyStore: historyStore,
                        motionTracker: motionTracker,
                        videoEngine: videoEngine,
                        activeHistoryItem: $activeHistoryItem,
                        autoStereoTrigger: autoStereoTrigger,
                        startInVRMode: startInVRMode,
                        onClose: closePlayer
                    )
                } else {
                    HomeLibraryView(
                        settingsStore: settingsStore,
                        historyStore: historyStore,
                        onOpenURL: { url in openVideo(url: url, autoPlay: true) },
                        onOpenHistoryItem: openHistoryItem,
                        onOpenCalibration: openCalibrationGrid
                    )
                }
            }
            .preferredColorScheme(.dark)
            .onOpenURL { url in
                openVideo(url: url, autoPlay: true)
            }
        }
    }

    private func openVideo(url: URL, autoPlay: Bool) {
        let detected = VRProjectionMode.detect(fromFilename: url.lastPathComponent)
        if let detected {
            settingsStore.settings.projection = detected
        } else {
            autoStereoTrigger += 1
        }
        let item = historyStore.recordOpen(url: url, projection: detected ?? settingsStore.settings.projection)
        activeHistoryItem = item
        startInVRMode = false
        videoEngine.load(url: url, startPosition: item.lastPosition, autoPlay: autoPlay)
        isPlayerPresented = true
    }

    private func openHistoryItem(_ item: VideoHistoryItem) {
        guard let url = historyStore.resolveURL(for: item) else { return }
        settingsStore.settings.projection = item.projectionMode
        let updated = historyStore.recordOpen(url: url, title: item.title, projection: item.projectionMode)
        activeHistoryItem = updated
        startInVRMode = false
        videoEngine.load(url: url, startPosition: updated.lastPosition, autoPlay: true)
        isPlayerPresented = true
    }

    private func openCalibrationGrid() {
        videoEngine.unload()
        activeHistoryItem = nil
        startInVRMode = true
        isPlayerPresented = true
    }

    private func closePlayer() {
        if let item = activeHistoryItem, videoEngine.hasVideo {
            historyStore.updateProgress(
                id: item.id,
                position: videoEngine.currentTime,
                duration: videoEngine.duration,
                projection: settingsStore.settings.projection
            )
        }
        videoEngine.unload()
        motionTracker.stopGyro()
        OrientationManager.setLandscapeLocked(false)
        isPlayerPresented = false
    }
}
