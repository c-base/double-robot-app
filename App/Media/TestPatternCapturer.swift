import CoreVideo
import QuartzCore
import UIKit
@preconcurrency import WebRTC

/// A 1280×720 BGRA test pattern at 30 fps for when there is no camera (simulator).
///
/// It behaves like a camera sensor: the buffer is landscape, and the "world" (a portrait scene
/// with a red "▲ TOP" at its top, "◀ LEFT" on its left, a clock and a moving box) is drawn into
/// it the way a front camera would capture it from the orientation in
/// `VideoRotationSource.simulatedSensorDegrees` (docked → an iPad upside down in the robot).
/// Each frame is tagged with `VideoRotationSource.current`, exactly like `CameraCapturer`, so
/// the browser shows "▲ TOP" upright when the tag is right (and turned by the trim otherwise).
///
/// A cyan square with "S0" sits at the buffer's raw top-left corner (sensor coordinates).
/// Where it ends up in the browser shows which rotation was actually applied: top-right for
/// 90 (normal portrait), bottom-left for 270 (docked), bottom-right for 180, top-left for 0.
final class TestPatternCapturer: RTCVideoCapturer, LocalCapturer, @unchecked Sendable {
    static let width = 1280
    static let height = 720
    static let fps = 30

    let name = "Test pattern"
    private let rotation: VideoRotationSource
    private let queue = DispatchQueue(label: "doublerobot.testpattern")
    private var timer: (any DispatchSourceTimer)?
    private var pool: CVPixelBufferPool?
    private var frameIndex = 0
    private let startTime = CACurrentMediaTime()

    init(delegate: any RTCVideoCapturerDelegate, rotation: VideoRotationSource) {
        self.rotation = rotation
        super.init(delegate: delegate)
    }

    func start() {
        queue.async { [self] in
            guard timer == nil else { return }
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now(), repeating: .nanoseconds(1_000_000_000 / Self.fps), leeway: .milliseconds(2))
            timer.setEventHandler { [weak self] in self?.renderFrame() }
            timer.resume()
            self.timer = timer
        }
    }

    func stop() {
        queue.async { [self] in
            timer?.cancel()
            timer = nil
        }
    }

    /// On `queue`.
    private func renderFrame() {
        guard let buffer = makeBuffer() else { return }
        let tag = rotation.current
        let sensor = rotation.simulatedSensorDegrees
        let settings = rotation.settings
        CVPixelBufferLockBaseAddress(buffer, [])
        if let context = CGContext(
            data: CVPixelBufferGetBaseAddress(buffer),
            width: Self.width, height: Self.height, bitsPerComponent: 8,
            bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ) {
            draw(in: context, tag: Int(tag.rawValue), sensor: sensor, settings: settings)
        }
        CVPixelBufferUnlockBaseAddress(buffer, [])
        frameIndex += 1
        let frame = RTCVideoFrame(
            buffer: RTCCVPixelBuffer(pixelBuffer: buffer),
            rotation: tag,
            timeStampNs: Int64(CACurrentMediaTime() * 1_000_000_000)
        )
        delegate?.capturer(self, didCapture: frame)
    }

    private func makeBuffer() -> CVPixelBuffer? {
        if pool == nil {
            let attributes: [String: Any] = [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: Self.width,
                kCVPixelBufferHeightKey as String: Self.height,
                kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
                kCVPixelBufferCGBitmapContextCompatibilityKey as String: true,
            ]
            CVPixelBufferPoolCreate(nil, nil, attributes as CFDictionary, &pool)
        }
        guard let pool else { return nil }
        var buffer: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer)
        return buffer
    }

    private func draw(in context: CGContext, tag: Int, sensor: Int, settings: VideoRotationSource.Settings) {
        let bufferSize = CGSize(width: Self.width, height: Self.height)
        // UIKit-style coordinates: origin top-left, y down.
        context.translateBy(x: 0, y: bufferSize.height)
        context.scaleBy(x: 1, y: -1)
        UIGraphicsPushContext(context)
        defer { UIGraphicsPopContext() }

        UIColor(white: 0.12, alpha: 1).setFill()
        context.fill(CGRect(origin: .zero, size: bufferSize))

        // The world, rotated counter-clockwise by `sensor` into the buffer, so a clockwise
        // rotation by the same angle shows it upright.
        context.saveGState()
        let portrait = sensor % 180 != 0
        let world = portrait ? CGSize(width: bufferSize.height, height: bufferSize.width) : bufferSize
        context.translateBy(x: bufferSize.width / 2, y: bufferSize.height / 2)
        context.rotate(by: -CGFloat(sensor) * .pi / 180)
        context.translateBy(x: -world.width / 2, y: -world.height / 2)
        drawWorld(in: context, size: world, tag: tag, settings: settings)
        context.restoreGState()

        // Sensor origin marker, in raw buffer coordinates.
        UIColor.cyan.setFill()
        context.fill(CGRect(x: 0, y: 0, width: 90, height: 90))
        text("S0", at: CGPoint(x: 45, y: 45), size: 36, color: .black, weight: .heavy)
    }

    private func drawWorld(in context: CGContext, size: CGSize, tag: Int, settings: VideoRotationSource.Settings) {
        // Color bars across the middle.
        let colors: [UIColor] = [.white, .yellow, .cyan, .green, .magenta, .red, .blue]
        let barWidth = size.width / CGFloat(colors.count)
        let barRect = CGRect(x: 0, y: size.height * 0.38, width: size.width, height: size.height * 0.16)
        for (i, color) in colors.enumerated() {
            color.setFill()
            context.fill(CGRect(x: CGFloat(i) * barWidth, y: barRect.minY, width: barWidth + 1, height: barRect.height))
        }

        // Moving box so frozen video is obvious.
        let t = CACurrentMediaTime() - startTime
        let travel = size.width - 80
        let x = (sin(t * 1.5) * 0.5 + 0.5) * travel
        UIColor.orange.setFill()
        context.fill(CGRect(x: x, y: size.height * 0.58, width: 80, height: 80))

        // Orientation markers.
        UIColor.red.setFill()
        context.fill(CGRect(x: 0, y: 0, width: size.width, height: 18))
        text("▲ TOP", at: CGPoint(x: size.width / 2, y: 80), size: 72, color: .red, weight: .black)
        text("◀ LEFT", at: CGPoint(x: 110, y: size.height * 0.30), size: 40, color: .yellow, weight: .bold)
        text("RIGHT ▶", at: CGPoint(x: size.width - 110, y: size.height * 0.30), size: 40, color: .green, weight: .bold)
        text("BOTTOM", at: CGPoint(x: size.width / 2, y: size.height - 50), size: 40, color: .white, weight: .bold)

        // Clock and frame info.
        let clock = Self.clockFormatter.string(from: Date())
        text(clock, at: CGPoint(x: size.width / 2, y: size.height * 0.24), size: 56, color: .white, weight: .semibold,
             monospaced: true)
        let info = "iPad test pattern · \(settings.docked ? "docked" : "auto") · tag \(tag)° · trim \(settings.trim)° · #\(frameIndex)"
        text(info, at: CGPoint(x: size.width / 2, y: size.height * 0.78), size: 22, color: .lightGray, weight: .regular)
    }

    private func text(
        _ string: String, at center: CGPoint, size: CGFloat, color: UIColor, weight: UIFont.Weight,
        monospaced: Bool = false
    ) {
        let font = monospaced
            ? UIFont.monospacedDigitSystemFont(ofSize: size, weight: weight)
            : UIFont.systemFont(ofSize: size, weight: weight)
        let attributed = NSAttributedString(string: string, attributes: [.font: font, .foregroundColor: color])
        let bounds = attributed.size()
        attributed.draw(at: CGPoint(x: center.x - bounds.width / 2, y: center.y - bounds.height / 2))
    }

    private static let clockFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss.SS"
        return formatter
    }()
}
