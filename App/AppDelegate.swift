import UIKit
@preconcurrency import WebRTC

final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        RTCInitializeSSL()
        return true
    }

    func applicationWillTerminate(_ application: UIApplication) {
        RTCCleanupSSL()
    }

    // TODO: return OrientationController.mask (see architecture plan, decision 6).
    func application(
        _ application: UIApplication,
        supportedInterfaceOrientationsFor window: UIWindow?
    ) -> UIInterfaceOrientationMask {
        .all
    }
}
