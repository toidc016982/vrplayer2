import MetalKit
import SwiftUI
import UIKit

/// Subclass supporting hardware Bluetooth keyboard / mini VR remote key commands.
final class VRKeyCommandMTKView: MTKView {
    var onTogglePlayPause: (() -> Void)?
    var onSkipBack: (() -> Void)?
    var onSkipForward: (() -> Void)?
    var onRecenter: (() -> Void)?

    override var canBecomeFirstResponder: Bool { true }

    override var keyCommands: [UIKeyCommand]? {
        [
            UIKeyCommand(input: " ", modifierFlags: [], action: #selector(cmdPlayPause)),
            UIKeyCommand(input: "\r", modifierFlags: [], action: #selector(cmdPlayPause)),
            UIKeyCommand(input: UIKeyCommand.inputLeftArrow, modifierFlags: [], action: #selector(cmdSkipBack)),
            UIKeyCommand(input: UIKeyCommand.inputRightArrow, modifierFlags: [], action: #selector(cmdSkipForward)),
            UIKeyCommand(input: UIKeyCommand.inputUpArrow, modifierFlags: [], action: #selector(cmdRecenter))
        ]
    }

    @objc private func cmdPlayPause() { onTogglePlayPause?() }
    @objc private func cmdSkipBack() { onSkipBack?() }
    @objc private func cmdSkipForward() { onSkipForward?() }
    @objc private func cmdRecenter() { onRecenter?() }
}

/// SwiftUI wrapper around MTKView with pan, tap (incl. top-center VR headset button), double-tap, pinch-FOV, and Bluetooth key commands.
struct VRMetalView: UIViewRepresentable {
    let motionTracker: MotionTracker
    let videoEngine: HybridVRVideoEngine
    let isStereo: Bool
    let opticalSettings: VROpticalSettings
    let videoSessionID: UUID
    let shouldAutoDetectStereo: Bool
    let redetectRequestID: UUID
    let cacheResetID: UUID
    let isPausedByLifecycle: Bool
    let onSingleTap: (CGPoint, CGSize) -> Void
    let onDoubleTap: () -> Void
    let onPinchFOV: (Float) -> Void
    let onRecenterKey: () -> Void
    let onVideoFPSUpdate: (Int) -> Void
    let onAutoDetectedProjection: (VRProjectionMode) -> Void
    let onAutoDetectNoResult: () -> Void

    /// Detects taps coming from a Chinese mobile VR headset's top-center mechanical screen plunger.
    static func isHeadsetButtonTap(location: CGPoint, in size: CGSize) -> Bool {
        guard size.width > 0, size.height > 0 else { return false }
        let nx = location.x / size.width
        let ny = location.y / size.height
        return nx >= 0.22 && nx <= 0.78 && ny >= 0.0 && ny <= 0.32
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(
            motionTracker: motionTracker,
            videoEngine: videoEngine,
            onSingleTap: onSingleTap,
            onDoubleTap: onDoubleTap,
            onPinchFOV: onPinchFOV
        )
    }

    func makeUIView(context: Context) -> VRKeyCommandMTKView {
        let mtkView = VRKeyCommandMTKView()
        mtkView.device = MTLCreateSystemDefaultDevice()
        mtkView.colorPixelFormat = .bgra8Unorm
        mtkView.clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        mtkView.framebufferOnly = true
        mtkView.contentScaleFactor = UIScreen.main.nativeScale
        mtkView.isPaused = isPausedByLifecycle
        mtkView.enableSetNeedsDisplay = false
        let initialFPS = opticalSettings.highRefreshRateEnabled
            ? max(60, UIScreen.main.maximumFramesPerSecond)
            : 60
        mtkView.preferredFramesPerSecond = initialFPS

        mtkView.onTogglePlayPause = { videoEngine.togglePlayPause() }
        mtkView.onSkipBack = { videoEngine.skip(by: -10) }
        mtkView.onSkipForward = { videoEngine.skip(by: 10) }
        mtkView.onRecenter = onRecenterKey

        let renderer = VRMetalRenderer(
            mtkView: mtkView,
            motionTracker: motionTracker,
            videoEngine: videoEngine
        )
        renderer?.isStereo = isStereo
        renderer?.opticalSettings = opticalSettings
        renderer?.targetFrameDuration = 1.0 / Double(initialFPS)
        renderer?.onVideoFPSUpdate = onVideoFPSUpdate
        renderer?.onAutoDetectedProjection = onAutoDetectedProjection
        renderer?.onAutoDetectNoResult = onAutoDetectNoResult
        context.coordinator.isStereo = isStereo
        context.coordinator.gazeEnabled = opticalSettings.gazeEnabled
        context.coordinator.lastVideoSessionID = videoSessionID
        context.coordinator.lastRedetectRequestID = redetectRequestID
        context.coordinator.lastCacheResetID = cacheResetID
        if shouldAutoDetectStereo {
            renderer?.armAutoStereoDetection()
        }
        context.coordinator.renderer = renderer
        mtkView.delegate = renderer

        let pan = UIPanGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handlePan(_:)))
        pan.maximumNumberOfTouches = 1

        let doubleTap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleDoubleTap))
        doubleTap.numberOfTapsRequired = 2
        doubleTap.delegate = context.coordinator
        context.coordinator.doubleTapGesture = doubleTap

        let singleTap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleSingleTap(_:)))
        singleTap.numberOfTapsRequired = 1
        singleTap.require(toFail: doubleTap)

        let pinch = UIPinchGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handlePinch(_:)))

        mtkView.addGestureRecognizer(pan)
        mtkView.addGestureRecognizer(doubleTap)
        mtkView.addGestureRecognizer(singleTap)
        mtkView.addGestureRecognizer(pinch)

        DispatchQueue.main.async {
            mtkView.becomeFirstResponder()
        }

        return mtkView
    }

    func updateUIView(_ uiView: VRKeyCommandMTKView, context: Context) {
        context.coordinator.isStereo = isStereo
        context.coordinator.gazeEnabled = opticalSettings.gazeEnabled
        context.coordinator.onSingleTap = onSingleTap
        context.coordinator.onDoubleTap = onDoubleTap
        context.coordinator.onPinchFOV = onPinchFOV
        context.coordinator.renderer?.isStereo = isStereo
        context.coordinator.renderer?.opticalSettings = opticalSettings
        let screen = uiView.window?.screen ?? UIScreen.main
        let desiredScale = screen.nativeScale
        if uiView.contentScaleFactor != desiredScale {
            uiView.contentScaleFactor = desiredScale
        }
        let targetFPS = opticalSettings.highRefreshRateEnabled
            ? max(60, screen.maximumFramesPerSecond)
            : 60
        if uiView.preferredFramesPerSecond != targetFPS {
            uiView.preferredFramesPerSecond = targetFPS
        }
        context.coordinator.renderer?.targetFrameDuration = 1.0 / Double(targetFPS)
        context.coordinator.renderer?.onVideoFPSUpdate = onVideoFPSUpdate
        context.coordinator.renderer?.onAutoDetectedProjection = onAutoDetectedProjection
        context.coordinator.renderer?.onAutoDetectNoResult = onAutoDetectNoResult

        if uiView.isPaused != isPausedByLifecycle {
            uiView.isPaused = isPausedByLifecycle
        }

        if videoSessionID != context.coordinator.lastVideoSessionID {
            context.coordinator.lastVideoSessionID = videoSessionID
            context.coordinator.renderer?.resetFrameCache()
            if shouldAutoDetectStereo {
                context.coordinator.renderer?.armAutoStereoDetection()
            }
        }

        if cacheResetID != context.coordinator.lastCacheResetID {
            context.coordinator.lastCacheResetID = cacheResetID
            context.coordinator.renderer?.resetFrameCache()
        }

        if redetectRequestID != context.coordinator.lastRedetectRequestID {
            context.coordinator.lastRedetectRequestID = redetectRequestID
            context.coordinator.renderer?.armAutoStereoDetection(runImmediatelyOnCachedFrame: true)
        }

        uiView.onRecenter = onRecenterKey

        if let orientation = uiView.window?.windowScene?.interfaceOrientation,
           orientation != .unknown {
            motionTracker.currentOrientation = orientation
        }
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        let motionTracker: MotionTracker
        let videoEngine: HybridVRVideoEngine
        var renderer: VRMetalRenderer?
        weak var doubleTapGesture: UITapGestureRecognizer?
        var isStereo: Bool = false
        var gazeEnabled: Bool = true

        var onSingleTap: (CGPoint, CGSize) -> Void
        var onDoubleTap: () -> Void
        var onPinchFOV: (Float) -> Void

        private var lastPanPoint: CGPoint = .zero
        private var currentSensitivity: Float = 1.0
        var lastVideoSessionID: UUID?
        var lastRedetectRequestID: UUID?
        var lastCacheResetID: UUID?

        init(
            motionTracker: MotionTracker,
            videoEngine: HybridVRVideoEngine,
            onSingleTap: @escaping (CGPoint, CGSize) -> Void,
            onDoubleTap: @escaping () -> Void,
            onPinchFOV: @escaping (Float) -> Void
        ) {
            self.motionTracker = motionTracker
            self.videoEngine = videoEngine
            self.onSingleTap = onSingleTap
            self.onDoubleTap = onDoubleTap
            self.onPinchFOV = onPinchFOV
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            // In VR headset mode with Gaze enabled, reject top-center touches from doubleTap immediately
            // so the mechanical headset button fires without waiting ~300ms or swallowing fast double taps.
            if gestureRecognizer === doubleTapGesture, isStereo, gazeEnabled, let view = gestureRecognizer.view {
                let loc = touch.location(in: view)
                if VRMetalView.isHeadsetButtonTap(location: loc, in: view.bounds.size) {
                    return false
                }
            }
            return true
        }

        @objc func handlePan(_ gesture: UIPanGestureRecognizer) {
            let point = gesture.location(in: gesture.view)
            switch gesture.state {
            case .began:
                lastPanPoint = point
                currentSensitivity = renderer?.opticalSettings.touchSensitivity ?? 1.0
            case .changed:
                let dx = Float(point.x - lastPanPoint.x)
                let dy = Float(point.y - lastPanPoint.y)
                lastPanPoint = point
                motionTracker.applyDrag(dx: dx, dy: dy, sensitivity: currentSensitivity)
            default:
                break
            }
        }

        @objc func handleSingleTap(_ gesture: UITapGestureRecognizer) {
            guard let view = gesture.view else {
                onSingleTap(.zero, .zero)
                return
            }
            onSingleTap(gesture.location(in: view), view.bounds.size)
        }

        @objc func handleDoubleTap() {
            onDoubleTap()
        }

        @objc func handlePinch(_ gesture: UIPinchGestureRecognizer) {
            guard gesture.state == .changed else { return }
            let scale = Float(gesture.scale)
            gesture.scale = 1.0
            if scale > 0.01 {
                onPinchFOV(scale)
            }
        }
    }
}
