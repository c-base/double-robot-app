import UIKit
@preconcurrency import WebRTC

final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        WebRTCRuntime.initialize()
        return true
    }

    func applicationWillTerminate(_ application: UIApplication) {
        RTCCleanupSSL()
    }

    /// `.portraitUpsideDown` when docked, everything otherwise (architecture plan, decision 6).
    func application(
        _ application: UIApplication,
        supportedInterfaceOrientationsFor window: UIWindow?
    ) -> UIInterfaceOrientationMask {
        OrientationController.shared.mask
    }
}

/// `RTCInitializeSSL` must run before the first peer connection factory. SwiftUI may create
/// the `App` (and with it `AppModel` → `MediaEngine`) before the delegate's launch callback, so
/// both call this.
@MainActor
enum WebRTCRuntime {
    private static var initialized = false

    static func initialize() {
        guard !initialized else { return }
        initialized = true
        RTCInitializeSSL()
    }
}
