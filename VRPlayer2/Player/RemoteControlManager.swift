import AVFoundation
import Foundation
import MediaPlayer
import SwiftUI
import UIKit

/// Adjusts iPhone / Bluetooth system output volume via a hidden MPVolumeView slider.
final class SystemVolumeController: ObservableObject {
    fileprivate let volumeView: MPVolumeView = {
        let view = MPVolumeView(frame: CGRect(x: -1000, y: -1000, width: 1, height: 1))
        view.alpha = 0.001
        view.isUserInteractionEnabled = false
        return view
    }()

    @discardableResult
    func adjustVolume(by delta: Float) -> Float {
        let current = AVAudioSession.sharedInstance().outputVolume
        let target = min(max(current + delta, 0.0), 1.0)
        if let slider = volumeView.subviews.compactMap({ $0 as? UISlider }).first {
            DispatchQueue.main.async {
                slider.value = target
                slider.sendActions(for: .valueChanged)
            }
        }
        return target
    }
}

/// Hosts the hidden MPVolumeView inside SwiftUI so system volume adjustments take effect on iOS devices.
struct SystemVolumeBridge: UIViewRepresentable {
    let controller: SystemVolumeController

    func makeUIView(context: Context) -> MPVolumeView {
        controller.volumeView
    }

    func updateUIView(_ uiView: MPVolumeView, context: Context) {}
}

/// Bridges Bluetooth headphones / VR remote media buttons to VRPlayer2 playback actions.
final class RemoteControlManager {
    private var isConfigured = false
    private var targets: [Any] = []

    var onPlay: (() -> Void)?
    var onPause: (() -> Void)?
    var onTogglePlayPause: (() -> Void)?
    var onSkipForward: (() -> Void)?
    var onSkipBackward: (() -> Void)?
    var onSeek: ((Double) -> Void)?

    func start() {
        guard !isConfigured else { return }
        isConfigured = true

        let center = MPRemoteCommandCenter.shared()

        center.playCommand.isEnabled = true
        targets.append(center.playCommand.addTarget { [weak self] _ in
            self?.onPlay?()
            return .success
        })

        center.pauseCommand.isEnabled = true
        targets.append(center.pauseCommand.addTarget { [weak self] _ in
            self?.onPause?()
            return .success
        })

        center.togglePlayPauseCommand.isEnabled = true
        targets.append(center.togglePlayPauseCommand.addTarget { [weak self] _ in
            self?.onTogglePlayPause?()
            return .success
        })

        center.skipForwardCommand.isEnabled = true
        center.skipForwardCommand.preferredIntervals = [10]
        targets.append(center.skipForwardCommand.addTarget { [weak self] _ in
            self?.onSkipForward?()
            return .success
        })

        center.skipBackwardCommand.isEnabled = true
        center.skipBackwardCommand.preferredIntervals = [10]
        targets.append(center.skipBackwardCommand.addTarget { [weak self] _ in
            self?.onSkipBackward?()
            return .success
        })

        center.nextTrackCommand.isEnabled = true
        targets.append(center.nextTrackCommand.addTarget { [weak self] _ in
            self?.onSkipForward?()
            return .success
        })

        center.previousTrackCommand.isEnabled = true
        targets.append(center.previousTrackCommand.addTarget { [weak self] _ in
            self?.onSkipBackward?()
            return .success
        })

        center.changePlaybackPositionCommand.isEnabled = true
        targets.append(center.changePlaybackPositionCommand.addTarget { [weak self] event in
            guard let posEvent = event as? MPChangePlaybackPositionCommandEvent else {
                return .commandFailed
            }
            self?.onSeek?(posEvent.positionTime)
            return .success
        })
    }

    func stop() {
        guard isConfigured else { return }
        isConfigured = false

        let center = MPRemoteCommandCenter.shared()
        center.playCommand.removeTarget(nil)
        center.pauseCommand.removeTarget(nil)
        center.togglePlayPauseCommand.removeTarget(nil)
        center.skipForwardCommand.removeTarget(nil)
        center.skipBackwardCommand.removeTarget(nil)
        center.nextTrackCommand.removeTarget(nil)
        center.previousTrackCommand.removeTarget(nil)
        center.changePlaybackPositionCommand.removeTarget(nil)
        targets.removeAll()
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
    }

    func updateNowPlaying(title: String, duration: Double, currentTime: Double, isPlaying: Bool, rate: Float) {
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: title,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: currentTime,
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? Double(rate) : 0.0
        ]
        if duration.isFinite && duration > 0 {
            info[MPMediaItemPropertyPlaybackDuration] = duration
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }
}
