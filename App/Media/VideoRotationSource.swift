import AVFoundation
import os
import UIKit
@preconcurrency import WebRTC

/// The `RTCVideoFrame.rotation` for outgoing camera frames. Pixels are never rotated in the app:
/// libwebrtc sends the rotation as the CVO RTP header extension and the browser rotates when it
/// renders (or libwebrtc rotates before encoding if the browser didn't negotiate CVO).
///
/// Convention (same as `RTCCameraVideoCapturer` and AVFoundation's `videoRotationAngle`): the
/// value is how far to rotate the sensor's landscape buffer clockwise so the picture is upright.
/// An iPad held in normal portrait needs 90; held upside down (docked: camera at the bottom)
/// it needs 270, i.e. portrait + 180.
///
/// - `docked`: fixed 270 + trim.
/// - `auto`, device: `AVCaptureDevice.RotationCoordinator.videoRotationAngleForHorizonLevelCapture`
///   (gravity based, so it works with the interface orientation locked) + trim.
/// - `auto`, simulator / no camera: derived from the interface orientation + trim.
///
/// Thread-safe: capturers read `current` on their own queues.
final class VideoRotationSource: Sendable {
    struct Settings: Sendable, Equatable {
        var docked: Bool
        /// 0, 90, 180 or 270, added clockwise.
        var trim: Int
    }

    private struct State {
        var settings = Settings(docked: true, trim: 0)
        /// From the rotation coordinator (device with a camera).
        var deviceAngle: Int?
        /// From the interface orientation (simulator, or before the coordinator reports).
        var interfaceAngle = 90
    }

    /// The angle for an iPad docked upside down.
    static let dockedAngle = 270

    private let state = OSAllocatedUnfairLock(initialState: State())

    func update(_ settings: Settings) {
        state.withLock { $0.settings = settings }
    }

    func setDeviceAngle(_ degrees: CGFloat) {
        let angle = Self.normalize(Int(degrees.rounded()))
        state.withLock { $0.deviceAngle = angle }
    }

    /// For the simulator: what a front camera would need in this interface orientation.
    func setInterfaceOrientation(_ orientation: UIInterfaceOrientation) {
        guard let angle = Self.frontCameraAngle(orientation) else { return }
        state.withLock { $0.interfaceAngle = angle }
    }

    /// The rotation to tag outgoing frames with.
    var current: RTCVideoRotation { RTCVideoRotation(rawValue: degrees) ?? ._0 }

    /// The rotation to tag outgoing frames with, in degrees.
    var degrees: Int {
        state.withLock { s in Self.normalize(Self.base(s) + s.settings.trim) }
    }

    /// For the test pattern: the physical orientation it pretends to be captured in, as the
    /// rotation an ideal camera would need (no trim). Docked → the iPad is upside down in the
    /// robot (270); auto → the interface orientation.
    var simulatedSensorDegrees: Int {
        state.withLock { Self.base($0) }
    }

    var settings: Settings { state.withLock { $0.settings } }

    private static func base(_ s: State) -> Int {
        s.settings.docked ? dockedAngle : (s.deviceAngle ?? s.interfaceAngle)
    }

    static func normalize(_ degrees: Int) -> Int {
        let snapped = Int((Double(degrees) / 90).rounded()) * 90
        return ((snapped % 360) + 360) % 360
    }

    /// Front camera, by interface orientation (matches `RTCCameraVideoCapturer`, which uses the
    /// device orientation: interface landscapeLeft = device landscapeRight).
    static func frontCameraAngle(_ orientation: UIInterfaceOrientation) -> Int? {
        switch orientation {
        case .portrait: 90
        case .portraitUpsideDown: 270
        case .landscapeLeft: 0
        case .landscapeRight: 180
        default: nil
        }
    }
}

/// Feeds `VideoRotationSource` from AVFoundation's rotation coordinator (device only).
@MainActor
final class RotationTracker {
    private let coordinator: AVCaptureDevice.RotationCoordinator
    private var observation: NSKeyValueObservation?

    init(device: AVCaptureDevice, source: VideoRotationSource) {
        coordinator = AVCaptureDevice.RotationCoordinator(device: device, previewLayer: nil)
        observation = coordinator.observe(\.videoRotationAngleForHorizonLevelCapture, options: [.initial, .new]) {
            @Sendable coordinator, _ in
            source.setDeviceAngle(coordinator.videoRotationAngleForHorizonLevelCapture)
        }
    }
}
