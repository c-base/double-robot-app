import SwiftUI
import UIKit

/// Layer 3 of the orientation design: if the system's interface orientation differs from the
/// desired one, rotate the content by the difference. The correction is computed from the
/// *actual* orientation, so content can't end up rotated twice: when the system honors the
/// request, the difference is 0.
struct OrientationCorrector: ViewModifier {
    /// `nil` = follow the system.
    let desired: UIInterfaceOrientation?
    let actual: UIInterfaceOrientation

    func body(content: Content) -> some View {
        let degrees = Self.correction(desired: desired, actual: actual)
        // Always the same view structure, so toggling the correction keeps the content's state.
        GeometryReader { proxy in
            let swap = degrees % 180 != 0
            let size = swap ? CGSize(width: proxy.size.height, height: proxy.size.width) : proxy.size
            content
                .frame(width: size.width, height: size.height)
                .rotationEffect(.degrees(Double(degrees)))
                .frame(width: proxy.size.width, height: proxy.size.height)
        }
        .ignoresSafeArea()
    }

    /// Clockwise degrees to rotate the content: 0, 90, 180 or 270.
    static func correction(desired: UIInterfaceOrientation?, actual: UIInterfaceOrientation) -> Int {
        guard let desired, let want = angle(desired), let have = angle(actual) else { return 0 }
        return ((want - have) % 360 + 360) % 360
    }

    /// How the interface is rotated on the physical screen, clockwise degrees, as it appears
    /// in a screenshot taken in the device's natural portrait orientation.
    static func angle(_ orientation: UIInterfaceOrientation) -> Int? {
        switch orientation {
        case .portrait: 0
        case .landscapeRight: 90      // device turned counter-clockwise (home button right)
        case .portraitUpsideDown: 180
        case .landscapeLeft: 270      // device turned clockwise (home button left)
        default: nil
        }
    }
}

extension View {
    func correctOrientation(desired: UIInterfaceOrientation?, actual: UIInterfaceOrientation) -> some View {
        modifier(OrientationCorrector(desired: desired, actual: actual))
    }
}
