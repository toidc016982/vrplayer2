import CoreMotion
import Foundation
import simd
import UIKit

/// Pure quaternion/matrix math helpers for 360° VR camera orientation and recentering.
enum VRMath {
    /// Converts CoreMotion Z-up world frame into Metal's Y-up (-Z forward) camera frame.
    static let worldCorrectionQuat = simd_quatf(angle: -.pi / 2, axis: simd_float3(1, 0, 0))

    static func screenCorrectionQuat(for orientation: UIInterfaceOrientation) -> simd_quatf {
        switch orientation {
        case .landscapeRight:
            return simd_quatf(angle: -.pi / 2, axis: simd_float3(0, 0, 1))
        case .landscapeLeft:
            return simd_quatf(angle: .pi / 2, axis: simd_float3(0, 0, 1))
        case .portraitUpsideDown:
            return simd_quatf(angle: .pi, axis: simd_float3(0, 0, 1))
        default:
            return simd_quatf(ix: 0, iy: 0, iz: 0, r: 1)
        }
    }

    static func cameraQuat(
        cmQuaternion: simd_quatf,
        orientation: UIInterfaceOrientation,
        yawOffset: Float,
        pitchOffset: Float = 0
    ) -> simd_quatf {
        let base = worldCorrectionQuat * cmQuaternion * screenCorrectionQuat(for: orientation)
        let yawQ = simd_quatf(angle: yawOffset, axis: simd_float3(0, 1, 0))
        let pitchQ = simd_quatf(angle: pitchOffset, axis: simd_float3(1, 0, 0))
        return simd_normalize(pitchQ * yawQ * base)
    }

    /// Computes yaw offset (around world +Y) that aligns current horizontal forward ray to (0, 0, -1).
    static func recenterYawOffset(
        cmQuaternion: simd_quatf,
        orientation: UIInterfaceOrientation
    ) -> Float {
        let base = worldCorrectionQuat * cmQuaternion * screenCorrectionQuat(for: orientation)
        let fwd = base.act(simd_float3(0, 0, -1))
        return atan2(fwd.x, -fwd.z)
    }

    /// Computes both yaw and pitch offsets (for lying-down / tilted recenter).
    static func recenterYawAndPitchOffsets(
        cmQuaternion: simd_quatf,
        orientation: UIInterfaceOrientation
    ) -> (yawOffset: Float, pitchOffset: Float) {
        let base = worldCorrectionQuat * cmQuaternion * screenCorrectionQuat(for: orientation)
        let yawOff = recenterYawOffset(cmQuaternion: cmQuaternion, orientation: orientation)
        let yawAligned = simd_quatf(angle: yawOff, axis: simd_float3(0, 1, 0)) * base
        let fwd = simd_normalize(yawAligned.act(simd_float3(0, 0, -1)))
        let pitch = asin(min(1, max(-1, fwd.y)))
        return (yawOff, -pitch)
    }

    static func manualCameraQuat(yaw: Float, pitch: Float) -> simd_quatf {
        let qYaw = simd_quatf(angle: yaw, axis: simd_float3(0, 1, 0))
        let qPitch = simd_quatf(angle: pitch, axis: simd_float3(1, 0, 0))
        return simd_normalize(qYaw * qPitch)
    }
}

/// 100Hz CoreMotion head-tracker + touch-pan camera controller.
final class MotionTracker: ObservableObject {
    @Published var gyroEnabled: Bool = false
    @Published private(set) var hasGyroData: Bool = false
    @Published private(set) var isAvailable: Bool = false

    var currentOrientation: UIInterfaceOrientation {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _currentOrientation
        }
        set {
            lock.lock()
            _currentOrientation = newValue
            lock.unlock()
        }
    }

    private let motionManager = CMMotionManager()
    private let motionQueue: OperationQueue = {
        let q = OperationQueue()
        q.name = "com.vrplayer2.motion"
        q.maxConcurrentOperationCount = 1
        return q
    }()

    private let lock = NSLock()
    private var _currentOrientation: UIInterfaceOrientation = .landscapeRight
    private var _deviceQuat = simd_quatf(ix: 0, iy: 0, iz: 0, r: 1)
    private var _yawOffset: Float = 0
    private var _pitchOffset: Float = 0
    private var _manualYaw: Float = 0
    private var _manualPitch: Float = 0
    private var _gyroEnabledInternal: Bool = false
    private var _hasGyroDataInternal: Bool = false
    private var orientationObserver: NSObjectProtocol?

    init() {
        isAvailable = motionManager.isDeviceMotionAvailable
        UIDevice.current.beginGeneratingDeviceOrientationNotifications()
        orientationObserver = NotificationCenter.default.addObserver(
            forName: UIDevice.orientationDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.refreshInterfaceOrientation()
        }
    }

    deinit {
        if let orientationObserver {
            NotificationCenter.default.removeObserver(orientationObserver)
        }
        UIDevice.current.endGeneratingDeviceOrientationNotifications()
        motionManager.stopDeviceMotionUpdates()
    }

    func refreshInterfaceOrientation() {
        let sceneOrientation = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first?
            .interfaceOrientation
        if let sceneOrientation, sceneOrientation != .unknown {
            currentOrientation = sceneOrientation
        }
    }

    func setGyroEnabled(_ enabled: Bool) {
        if enabled {
            startGyro()
        } else {
            stopGyro()
        }
    }

    func startGyro() {
        guard motionManager.isDeviceMotionAvailable else {
            isAvailable = false
            return
        }
        refreshInterfaceOrientation()
        isAvailable = true
        lock.lock()
        _gyroEnabledInternal = true
        lock.unlock()
        gyroEnabled = true

        if !motionManager.isDeviceMotionActive {
            motionManager.deviceMotionUpdateInterval = 1.0 / 100.0
            // .xArbitraryZVertical avoids magnetometer drift inside magnetic VR headsets.
            motionManager.startDeviceMotionUpdates(using: .xArbitraryZVertical, to: motionQueue) { [weak self] motion, _ in
                guard let self, let motion else { return }
                let q = motion.attitude.quaternion
                let simdQ = simd_quatf(ix: Float(q.x), iy: Float(q.y), iz: Float(q.z), r: Float(q.w))
                self.lock.lock()
                self._deviceQuat = simdQ
                let firstSample = !self._hasGyroDataInternal
                self._hasGyroDataInternal = true
                self.lock.unlock()

                if firstSample {
                    DispatchQueue.main.async {
                        self.hasGyroData = true
                    }
                }
            }
        }
    }

    func stopGyro() {
        lock.lock()
        _gyroEnabledInternal = false
        lock.unlock()
        gyroEnabled = false
        if motionManager.isDeviceMotionActive {
            motionManager.stopDeviceMotionUpdates()
        }
    }

    func recenter(includePitch: Bool = false) {
        lock.lock()
        if _gyroEnabledInternal && _hasGyroDataInternal {
            if includePitch {
                let offsets = VRMath.recenterYawAndPitchOffsets(
                    cmQuaternion: _deviceQuat,
                    orientation: _currentOrientation
                )
                _yawOffset = offsets.yawOffset
                _pitchOffset = offsets.pitchOffset
            } else {
                _yawOffset = VRMath.recenterYawOffset(
                    cmQuaternion: _deviceQuat,
                    orientation: _currentOrientation
                )
                _pitchOffset = 0
            }
        } else {
            _manualYaw = 0
            _manualPitch = 0
        }
        lock.unlock()
    }

    func applyDrag(dx: Float, dy: Float, sensitivity: Float) {
        let scale: Float = 0.0035 * sensitivity
        let maxPitch: Float = 85.0 * (.pi / 180.0)

        lock.lock()
        if _gyroEnabledInternal && _hasGyroDataInternal {
            _yawOffset += dx * scale
        } else {
            _manualYaw += dx * scale
            _manualPitch = min(maxPitch, max(-maxPitch, _manualPitch + dy * scale))
        }
        lock.unlock()
    }

    /// Returns current head/camera look angles in degrees relative to the recentered forward direction.
    func currentLookAngles() -> (yawDegrees: Float, pitchDegrees: Float) {
        let mat = currentRotationMatrix()
        let dir = simd_normalize(mat * simd_float3(0, 0, -1))
        let yaw = atan2(dir.x, -dir.z) * (180.0 / .pi)
        let pitch = asin(min(1, max(-1, dir.y))) * (180.0 / .pi)
        return (yaw, pitch)
    }

    /// Thread-safe 3x3 rotation matrix sampled every frame by Metal's render loop.
    func currentRotationMatrix() -> simd_float3x3 {
        lock.lock()
        let useGyro = _gyroEnabledInternal && _hasGyroDataInternal
        let devQ = _deviceQuat
        let orient = _currentOrientation
        let yawOff = _yawOffset
        let pitchOff = _pitchOffset
        let mYaw = _manualYaw
        let mPitch = _manualPitch
        lock.unlock()

        let finalQuat: simd_quatf
        if useGyro {
            finalQuat = VRMath.cameraQuat(
                cmQuaternion: devQ,
                orientation: orient,
                yawOffset: yawOff,
                pitchOffset: pitchOff
            )
        } else {
            finalQuat = VRMath.manualCameraQuat(yaw: mYaw, pitch: mPitch)
        }
        return simd_float3x3(finalQuat)
    }
}
