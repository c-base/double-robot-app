import os
import UIKit

/// Layer 2 of the orientation design (architecture plan, decision 6): tells UIKit which
/// interface orientations the app supports and asks the scene to rotate. iPadOS may ignore the
/// request (rotation lock, iPadOS 26 quirks); `OrientationCorrector` covers that case.
@MainActor
final class OrientationController {
    static let shared = OrientationController()

    private let logger = Logger(subsystem: "doublerobot", category: "orientation")
    private(set) var mode: DisplayOrientation = .docked

    /// What `AppDelegate.application(_:supportedInterfaceOrientationsFor:)` returns.
    var mask: UIInterfaceOrientationMask {
        if Self.simulateRefusal { return .all }
        return mode == .docked ? .portraitUpsideDown : .all
    }

    /// DEBUG `-SimulateOrientationRefusal YES`: never ask the system to rotate, so only
    /// `OrientationCorrector` turns the UI (tests the fallback path in the simulator).
    private static let simulateRefusal: Bool = {
        #if DEBUG
        UserDefaults.standard.bool(forKey: "SimulateOrientationRefusal")
        #else
        false
        #endif
    }()

    /// The orientation the content should end up in, or `nil` to follow the system.
    var desiredOrientation: UIInterfaceOrientation? { mode == .docked ? .portraitUpsideDown : nil }

    func apply(_ mode: DisplayOrientation) {
        self.mode = mode
        requestUpdate()
    }

    /// Re-requests the current mask from every scene (also after the scene becomes active).
    func requestUpdate() {
        guard !Self.simulateRefusal else { return }
        let mask = mask
        for case let scene as UIWindowScene in UIApplication.shared.connectedScenes {
            for window in scene.windows {
                window.rootViewController?.setNeedsUpdateOfSupportedInterfaceOrientations()
            }
            let logger = logger
            scene.requestGeometryUpdate(.iOS(interfaceOrientations: mask)) { @Sendable error in
                logger.notice("geometry update refused: \(error.localizedDescription, privacy: .public)")
            }
        }
    }
}
