import AVFoundation
import os
@preconcurrency import WebRTC

/// A video source the engine can start and stop.
protocol LocalCapturer: AnyObject, Sendable {
    /// Shown in the settings, e.g. "Front camera".
    var name: String { get }
    func start()
    func stop()
}

/// Front camera → `RTCVideoFrame`s tagged with `VideoRotationSource.current`.
///
/// The connection's `videoRotationAngle` stays 0, so buffers stay in the sensor's native
/// landscape orientation (NV12, no copy); the rotation travels as frame metadata. All mutable
/// state lives on `queue`.
final class CameraCapturer: RTCVideoCapturer, AVCaptureVideoDataOutputSampleBufferDelegate, LocalCapturer,
    @unchecked Sendable
{
    let name = "Front camera"
    private let device: AVCaptureDevice
    private let rotation: VideoRotationSource
    private let queue = DispatchQueue(label: "doublerobot.camera")
    private let session = AVCaptureSession()
    private let logger = Logger(subsystem: "doublerobot", category: "camera")
    private var configured = false
    private var wantRunning = false

    init(device: AVCaptureDevice, delegate: any RTCVideoCapturerDelegate, rotation: VideoRotationSource) {
        self.device = device
        self.rotation = rotation
        super.init(delegate: delegate)
    }

    static func frontCamera() -> AVCaptureDevice? {
        AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .front)
    }

    func start() {
        queue.async { [self] in
            wantRunning = true
            switch AVCaptureDevice.authorizationStatus(for: .video) {
            case .authorized:
                run()
            case .notDetermined:
                AVCaptureDevice.requestAccess(for: .video) { @Sendable [self] granted in
                    queue.async { [self] in
                        if granted { run() } else { logger.error("camera access denied") }
                    }
                }
            default:
                logger.error("camera access denied; enable it in Settings › Privacy › Camera")
            }
        }
    }

    func stop() {
        queue.async { [self] in
            wantRunning = false
            if session.isRunning { session.stopRunning() }
        }
    }

    /// On `queue`.
    private func run() {
        guard wantRunning else { return }
        if !configured {
            configured = configure()
            guard configured else { return }
        }
        if !session.isRunning { session.startRunning() }
    }

    /// On `queue`.
    private func configure() -> Bool {
        session.beginConfiguration()
        defer { session.commitConfiguration() }
        session.automaticallyConfiguresApplicationAudioSession = false
        if session.canSetSessionPreset(.hd1280x720) { session.sessionPreset = .hd1280x720 }
        do {
            let input = try AVCaptureDeviceInput(device: device)
            guard session.canAddInput(input) else { throw CaptureError.cannotAdd("input") }
            session.addInput(input)
            let output = AVCaptureVideoDataOutput()
            output.videoSettings = [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
            ]
            output.alwaysDiscardsLateVideoFrames = true
            output.setSampleBufferDelegate(self, queue: queue)
            guard session.canAddOutput(output) else { throw CaptureError.cannotAdd("output") }
            session.addOutput(output)
            // Rotation stays 0 and nothing is mirrored: the remote side sees the room as it is.
            if let connection = output.connection(with: .video) {
                if connection.isVideoMirroringSupported {
                    connection.automaticallyAdjustsVideoMirroring = false
                    connection.isVideoMirrored = false
                }
            }
            try device.lockForConfiguration()
            device.activeVideoMinFrameDuration = CMTime(value: 1, timescale: 30)
            device.activeVideoMaxFrameDuration = CMTime(value: 1, timescale: 30)
            device.unlockForConfiguration()
            return true
        } catch {
            logger.error("camera setup failed: \(String(describing: error), privacy: .public)")
            return false
        }
    }

    func captureOutput(
        _ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection
    ) {
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let seconds = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sampleBuffer))
        let frame = RTCVideoFrame(
            buffer: RTCCVPixelBuffer(pixelBuffer: pixelBuffer),
            rotation: rotation.current,
            timeStampNs: Int64(seconds * 1_000_000_000)
        )
        delegate?.capturer(self, didCapture: frame)
    }

    private enum CaptureError: Error {
        case cannotAdd(String)
    }
}
