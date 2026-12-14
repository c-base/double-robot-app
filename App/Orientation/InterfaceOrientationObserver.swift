import Observation
import os
import SwiftUI
import UIKit

/// The interface orientation the system actually uses, from KVO on
/// `UIWindowScene.effectiveGeometry` (it also fires on portrait ↔ upside-down flips, which
/// `layoutSubviews` doesn't). Attach with `.background(InterfaceOrientationProbe(observer:))`.
@MainActor
@Observable
final class InterfaceOrientationObserver {
    private(set) var orientation: UIInterfaceOrientation = .unknown
    /// Called on every change, e.g. to feed the simulator's camera rotation.
    @ObservationIgnored var onChange: ((UIInterfaceOrientation) -> Void)?
    @ObservationIgnored private var observation: NSKeyValueObservation?
    @ObservationIgnored private weak var scene: UIWindowScene?

    func attach(to scene: UIWindowScene) {
        guard scene !== self.scene else { return }
        self.scene = scene
        update(scene.effectiveGeometry.interfaceOrientation)
        observation = scene.observe(\.effectiveGeometry, options: [.new]) { @Sendable [weak self] scene, _ in
            // KVO fires on the main thread for scene geometry; hop defensively if it doesn't.
            if Thread.isMainThread {
                MainActor.assumeIsolated { self?.update(scene.effectiveGeometry.interfaceOrientation) }
            } else {
                Task { @MainActor in self?.update(scene.effectiveGeometry.interfaceOrientation) }
            }
        }
    }

    private func update(_ orientation: UIInterfaceOrientation) {
        guard orientation != self.orientation else { return }
        logPhysicalMapping(orientation)
        self.orientation = orientation
        onChange?(orientation)
    }

    /// Logs where the interface's top-left corner sits in the screen's fixed (natural portrait)
    /// coordinate space: (0, 0) = upright, (width, height) = upside down on the physical panel.
    private func logPhysicalMapping(_ orientation: UIInterfaceOrientation) {
        guard let screen = scene?.screen else { return }
        let origin = screen.coordinateSpace.convert(CGPoint.zero, to: screen.fixedCoordinateSpace)
        let fixed = screen.fixedCoordinateSpace.bounds.size
        Logger(subsystem: "doublerobot", category: "orientation").notice("""
            interface orientation \(orientation.rawValue) (1 portrait, 2 upside down, 3 landscapeLeft, \
            4 landscapeRight), device orientation \(UIDevice.current.orientation.rawValue); interface top-left \
            at (\(Int(origin.x)), \(Int(origin.y))) of the \(Int(fixed.width))×\(Int(fixed.height)) panel
            """)
    }
}

/// An invisible view that finds its window scene and hands it to the observer.
struct InterfaceOrientationProbe: UIViewRepresentable {
    let observer: InterfaceOrientationObserver

    func makeUIView(context: Context) -> ProbeView {
        let view = ProbeView()
        view.observer = observer
        view.isUserInteractionEnabled = false
        return view
    }

    func updateUIView(_ uiView: ProbeView, context: Context) {}

    final class ProbeView: UIView {
        var observer: InterfaceOrientationObserver?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if let scene = window?.windowScene { observer?.attach(to: scene) }
        }
    }
}
