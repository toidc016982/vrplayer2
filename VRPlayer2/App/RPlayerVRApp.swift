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
    @State private var videoSessionID = UUID()
    @State private var shouldAutoDetectStereo = false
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
                        videoSessionID: videoSessionID,
                        shouldAutoDetectStereo: shouldAutoDetectStereo,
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

    private func saveActiveProgressIfNeeded() {
        if let item = activeHistoryItem, videoEngine.hasVideo {
            historyStore.updateProgress(
                id: item.id,
                position: videoEngine.currentTime,
                duration: videoEngine.duration,
                projection: settingsStore.settings.projection
            )
        }
    }

    private func openVideo(url: URL, autoPlay: Bool) {
        saveActiveProgressIfNeeded()
        let detected = VRProjectionMode.detect(fromFilename: url.lastPathComponent)
        let existing = historyStore.existingItem(for: url)
        let initialProjection: VRProjectionMode
        if let detected {
            initialProjection = detected
            settingsStore.settings.projection = detected
            shouldAutoDetectStereo = false
        } else if let existing {
            initialProjection = existing.projectionMode
            settingsStore.settings.projection = existing.projectionMode
            shouldAutoDetectStereo = false
        } else {
            initialProjection = settingsStore.settings.projection
            shouldAutoDetectStereo = true
        }
        videoSessionID = UUID()
        videoEngine.setBackendPreference(settingsStore.settings.backendPreference, reloadIfNeeded: false)
        let item = historyStore.recordOpen(url: url, projection: initialProjection)
        activeHistoryItem = item
        startInVRMode = false
        videoEngine.load(url: url, startPosition: item.lastPosition, autoPlay: autoPlay)
        isPlayerPresented = true
    }

    private func openHistoryItem(_ item: VideoHistoryItem, resolvedURL: URL) {
        saveActiveProgressIfNeeded()
        settingsStore.settings.projection = item.projectionMode
        shouldAutoDetectStereo = false
        videoSessionID = UUID()
        videoEngine.setBackendPreference(settingsStore.settings.backendPreference, reloadIfNeeded: false)
        let updated = historyStore.recordOpen(url: resolvedURL, title: item.title, projection: item.projectionMode)
        activeHistoryItem = updated
        startInVRMode = false
        videoEngine.load(url: resolvedURL, startPosition: updated.lastPosition, autoPlay: true)
        isPlayerPresented = true
    }

    private func openCalibrationGrid() {
        videoEngine.unload()
        activeHistoryItem = nil
        shouldAutoDetectStereo = false
        videoSessionID = UUID()
        startInVRMode = true
        isPlayerPresented = true
    }

    private func closePlayer() {
        saveActiveProgressIfNeeded()
        videoEngine.unload()
        motionTracker.stopGyro()
        OrientationManager.setLandscapeLocked(false)
        isPlayerPresented = false
    }
}
