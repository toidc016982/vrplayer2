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

/// SwiftUI wrapper around MTKView with pan, tap, double-tap, pinch-FOV, and Bluetooth key commands.
struct VRMetalView: UIViewRepresentable {
    let motionTracker: MotionTracker
    let videoEngine: HybridVRVideoEngine
    let isStereo: Bool
    let opticalSettings: VROpticalSettings
    let autoStereoTrigger: Int
    let onSingleTap: () -> Void
    let onDoubleTap: () -> Void
    let onPinchFOV: (Float) -> Void
    let onRecenterKey: () -> Void
    let onVideoFPSUpdate: (Int) -> Void
    let onAutoDetectedProjection: (VRProjectionMode) -> Void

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
        mtkView.isPaused = false
        mtkView.enableSetNeedsDisplay = false
        mtkView.preferredFramesPerSecond = 60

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
        renderer?.onVideoFPSUpdate = onVideoFPSUpdate
        renderer?.onAutoDetectedProjection = onAutoDetectedProjection
        if autoStereoTrigger != context.coordinator.lastAutoStereoTrigger {
            context.coordinator.lastAutoStereoTrigger = autoStereoTrigger
            if autoStereoTrigger > 0 {
                renderer?.armAutoStereoDetection()
            }
        }
        context.coordinator.renderer = renderer
        mtkView.delegate = renderer

        let pan = UIPanGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handlePan(_:)))
        pan.maximumNumberOfTouches = 1

        let doubleTap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleDoubleTap))
        doubleTap.numberOfTapsRequired = 2

        let singleTap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleSingleTap))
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
        context.coordinator.onSingleTap = onSingleTap
        context.coordinator.onDoubleTap = onDoubleTap
        context.coordinator.onPinchFOV = onPinchFOV
        context.coordinator.renderer?.isStereo = isStereo
        context.coordinator.renderer?.opticalSettings = opticalSettings
        context.coordinator.renderer?.onVideoFPSUpdate = onVideoFPSUpdate
        context.coordinator.renderer?.onAutoDetectedProjection = onAutoDetectedProjection
        if autoStereoTrigger != context.coordinator.lastAutoStereoTrigger {
            context.coordinator.lastAutoStereoTrigger = autoStereoTrigger
            if autoStereoTrigger > 0 {
                context.coordinator.renderer?.armAutoStereoDetection()
            }
        }

        uiView.onRecenter = onRecenterKey

        if let orientation = uiView.window?.windowScene?.interfaceOrientation,
           orientation != .unknown {
            motionTracker.currentOrientation = orientation
        }
    }

    final class Coordinator: NSObject {
        let motionTracker: MotionTracker
        let videoEngine: HybridVRVideoEngine
        var renderer: VRMetalRenderer?

        var onSingleTap: () -> Void
        var onDoubleTap: () -> Void
        var onPinchFOV: (Float) -> Void

        private var lastPanPoint: CGPoint = .zero
        private var currentSensitivity: Float = 1.0
        var lastAutoStereoTrigger: Int = 0

        init(
            motionTracker: MotionTracker,
            videoEngine: HybridVRVideoEngine,
            onSingleTap: @escaping () -> Void,
            onDoubleTap: @escaping () -> Void,
            onPinchFOV: @escaping (Float) -> Void
        ) {
            self.motionTracker = motionTracker
            self.videoEngine = videoEngine
            self.onSingleTap = onSingleTap
            self.onDoubleTap = onDoubleTap
            self.onPinchFOV = onPinchFOV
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

        @objc func handleSingleTap() {
            onSingleTap()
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
