import SwiftUI
import UIKit

/// AppDelegate bridging UIKit orientation mask lock for VR headset mode.
final class VRAppDelegate: NSObject, UIApplicationDelegate {
    static var orientationLock: UIInterfaceOrientationMask = .allButUpsideDown

    func application(
        _ application: UIApplication,
        supportedInterfaceOrientationsFor window: UIWindow?
    ) -> UIInterfaceOrientationMask {
        Self.orientationLock
    }
}

/// Manages landscape orientation lock when entering VR headset mode on iOS 16+.
enum OrientationManager {
    static func setLandscapeLocked(_ locked: Bool) {
        let mask: UIInterfaceOrientationMask = locked ? .landscape : .allButUpsideDown
        VRAppDelegate.orientationLock = mask

        guard let scene = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .first else {
            return
        }

        if let rootVC = scene.windows.first?.rootViewController {
            rootVC.setNeedsUpdateOfSupportedInterfaceOrientations()
        }

        let prefs = UIWindowScene.GeometryPreferences.iOS(interfaceOrientations: mask)
        scene.requestGeometryUpdate(prefs) { _ in }
    }
}
