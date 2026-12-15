#if os(iOS) && canImport(ExternalAccessory)
import DoubleProtocol
import ExternalAccessory
import Foundation
import os

/// The real robot over External Accessory (`com.doublerobotics.pancho`).
///
/// `@MainActor` because EA streams are scheduled on the main run loop and `EAAccessoryManager`
/// notifications arrive on main. The protocol logic lives in `RobotLink`; this class only moves
/// bytes and drives the 50 ms tick.
///
/// After `start()` it connects to the first accessory offering the Double protocol, and
/// reconnects whenever one shows up. `accessoryDiagnostics` / `diagnosticsUpdates()` show what
/// iOS exposes; the same information goes to `os_log` (subsystem `doublerobot`, category `robot`,
/// wire hex dumps at debug level).
@MainActor
public final class ExternalAccessoryRobot: RobotController {
    public static let protocolString = "com.doublerobotics.pancho"

    public private(set) var status = RobotStatus.disconnected
    /// EA visibility, session state and counters. Counters refresh at most once a second.
    public private(set) var accessoryDiagnostics = AccessoryDiagnostics()

    private static let tickInterval: Duration = .milliseconds(50)
    private static let reconnectInterval: Duration = .seconds(2)
    private static let diagnosticsInterval: Duration = .seconds(1)
    private static let shutdownStopDuration: Duration = .milliseconds(500)
    /// Queued output beyond this is dropped (oldest first); the robot isn't reading.
    private static let maxQueuedBytes = 4096

    private let logger = Logger(subsystem: "doublerobot", category: "robot")
    private let clock = ContinuousClock()
    private let statusBroadcaster = Broadcaster<RobotStatus>()
    private let diagnosticsBroadcaster = Broadcaster<AccessoryDiagnostics>()

    private var link = RobotLink()
    private var connection: Connection?
    private var observers: [any NSObjectProtocol] = []
    private var tickTask: Task<Void, Never>?
    private var started = false
    private var shuttingDown = false
    private var startAfterShutdown = false
    private var lastReconnectAttempt: ContinuousClock.Instant?
    private var lastDiagnosticsPublish: ContinuousClock.Instant?
    private var publishedDiagnostics: AccessoryDiagnostics?
    private var lastOnceEvent: String?

    /// Output waiting for stream space: whole chunks; the first may be partly written.
    private var outQueue: [[UInt8]] = []
    private var outOffset = 0

    private struct Connection {
        let accessory: EAAccessory
        let session: EASession
        let input: InputStream
        let output: OutputStream
        let proxy: StreamProxy
    }

    public init() {
        accessoryDiagnostics.protocolDeclaredInInfoPlist = Self.infoPlistDeclaresProtocol()
    }

    deinit {
        statusBroadcaster.finish()
        diagnosticsBroadcaster.finish()
    }

    // MARK: RobotController

    public func start() async {
        if shuttingDown {
            startAfterShutdown = true
            return
        }
        guard !started else { return }
        started = true
        let manager = EAAccessoryManager.shared()
        manager.registerForLocalNotifications()
        let center = NotificationCenter.default
        for name in [Notification.Name.EAAccessoryDidConnect, .EAAccessoryDidDisconnect] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                let event = note.name == .EAAccessoryDidConnect ? "accessory connected" : "accessory disconnected"
                MainActor.assumeIsolated { self?.accessoriesChanged(event) }
            })
        }
        note("started; Info.plist declares protocol: \(accessoryDiagnostics.protocolDeclaredInInfoPlist)")
        tickTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.tickInterval)
                guard let self else { return }
                self.tick()
            }
        }
        connectIfPossible()
    }

    public func shutdown() async {
        guard started, !shuttingDown else { return }
        shuttingDown = true
        if connection != nil {
            enqueue(link.stop(now: clock.now))
            let end = clock.now + Self.shutdownStopDuration
            while clock.now < end {
                try? await Task.sleep(for: .milliseconds(100))
                enqueue(link.sendDriveNow(now: clock.now))
            }
        }
        disconnect(reason: "shutdown")
        tickTask?.cancel()
        tickTask = nil
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers = []
        EAAccessoryManager.shared().unregisterForLocalNotifications()
        started = false
        shuttingDown = false
        note("stopped")
        if startAfterShutdown {
            startAfterShutdown = false
            await start()
        }
    }

    public func drive(throttle: Double, turn: Double) async {
        guard !shuttingDown else { return }
        enqueue(link.drive(throttle: throttle, turn: turn, now: clock.now))
    }

    public func pole(_ action: PoleAction) async {
        guard !shuttingDown else { return }
        enqueue(link.pole(action, now: clock.now))
    }

    public func deployKickstand() async {
        guard !shuttingDown else { return }
        enqueue(link.deployKickstand(now: clock.now))
    }

    public func retractKickstand() async {
        guard !shuttingDown else { return }
        if connection != nil, !link.canDrive {
            note("kickstand retract ignored: the robot hasn't reported firmware > 0")
        }
        enqueue(link.retractKickstand(now: clock.now))
    }

    public func stop() async {
        enqueue(link.stop(now: clock.now))
    }

    public func setHeadPower(_ on: Bool) async {
        enqueue(link.setHeadPower(on, now: clock.now))
    }

    public func requestStatus() async {
        enqueue(link.requestStatus(now: clock.now))
    }

    public func statusUpdates() async -> AsyncStream<RobotStatus> {
        statusBroadcaster.subscribe(current: status)
    }

    /// The current diagnostics first, then changes (at most about once a second for counters).
    public func diagnosticsUpdates() -> AsyncStream<AccessoryDiagnostics> {
        diagnosticsBroadcaster.subscribe(current: accessoryDiagnostics)
    }

    // MARK: Connection

    private func accessoriesChanged(_ event: String) {
        note(event)
        accessoryDiagnostics.accessories = EAAccessoryManager.shared().connectedAccessories.map(Self.describe)
        if let connection, !connection.accessory.isConnected {
            disconnect(reason: "accessory went away")
        }
        connectIfPossible()
    }

    private func connectIfPossible() {
        guard started, !shuttingDown, connection == nil else { return }
        lastReconnectAttempt = clock.now
        let accessories = EAAccessoryManager.shared().connectedAccessories
        accessoryDiagnostics.accessories = accessories.map(Self.describe)
        guard let accessory = accessories.first(where: { $0.protocolStrings.contains(Self.protocolString) }) else {
            noteOnce("no accessory offers \(Self.protocolString); visible: "
                + (accessories.isEmpty ? "none" : accessories.map { "\($0.name) \($0.protocolStrings)" }.joined(separator: ", ")))
            publishDiagnostics(force: true)
            return
        }
        guard let session = EASession(accessory: accessory, forProtocol: Self.protocolString),
              let input = session.inputStream, let output = session.outputStream
        else {
            accessoryDiagnostics.lastError = "EASession failed for \(accessory.name)"
            noteOnce("EASession(accessory: \(accessory.name)) failed")
            publishDiagnostics(force: true)
            return
        }
        lastOnceEvent = nil
        let proxy = StreamProxy(owner: self)
        for stream in [input, output] as [Stream] {
            stream.delegate = proxy
            // .common, not .default: the main run loop runs in tracking mode while a scroll view
            // or gesture is active, and the streams must keep flowing then.
            stream.schedule(in: .main, forMode: .common)
            stream.open()
        }
        connection = Connection(accessory: accessory, session: session, input: input, output: output, proxy: proxy)
        outQueue = []
        outOffset = 0
        accessoryDiagnostics.sessionOpen = true
        accessoryDiagnostics.lastError = nil
        note("session open: \(accessory.name) serial \(accessory.serialNumber) fw \(accessory.firmwareRevision)")
        enqueue(link.open(now: clock.now))
        syncStatus()
    }

    private func disconnect(reason: String) {
        guard let connection else { return }
        for stream in [connection.input, connection.output] as [Stream] {
            stream.delegate = nil
            stream.close()
            stream.remove(from: .main, forMode: .common)
        }
        self.connection = nil
        outQueue = []
        outOffset = 0
        link.close()
        accessoryDiagnostics.sessionOpen = false
        accessoryDiagnostics.robotAnswered = false
        note("session closed: \(reason)")
        syncStatus()
    }

    // MARK: Streams

    fileprivate func handle(_ event: Stream.Event, isInput: Bool, error: String?) {
        guard let connection else { return }
        switch event {
        case .hasBytesAvailable where isInput:
            read(connection.input)
        case .hasSpaceAvailable where !isInput:
            flush()
        case .errorOccurred:
            accessoryDiagnostics.lastError = error ?? "stream error"
            disconnect(reason: "stream error: \(error ?? "unknown")")
        case .endEncountered:
            disconnect(reason: "stream ended")
        default:
            break
        }
    }

    private func read(_ input: InputStream) {
        var buffer = [UInt8](repeating: 0, count: 512)
        while connection != nil, input.hasBytesAvailable {
            let n = input.read(&buffer, maxLength: buffer.count)
            guard n > 0 else { break }
            let chunk = buffer[..<n]
            accessoryDiagnostics.bytesReceived += n
            logger.debug("RX \(hexString(chunk), privacy: .public)")
            let output = link.receive(chunk, now: clock.now)
            enqueue(output.bytes)
            for message in output.messages { log(message) }
            syncStatus()
        }
    }

    private func enqueue(_ bytes: [UInt8]) {
        guard !bytes.isEmpty, connection != nil else { return }
        logger.debug("TX \(hexString(bytes), privacy: .public)")
        outQueue.append(bytes)
        var queued = outQueue.reduce(0) { $0 + $1.count } - outOffset
        while queued > Self.maxQueuedBytes, outQueue.count > 1 {
            queued -= outQueue.remove(at: 1).count
            noteOnce("output stream stalled; dropping queued packets")
        }
        flush()
    }

    private func flush() {
        guard let output = connection?.output else { return }
        while let head = outQueue.first, output.hasSpaceAvailable {
            let written = head.withUnsafeBufferPointer { buffer in
                output.write(buffer.baseAddress! + outOffset, maxLength: buffer.count - outOffset)
            }
            guard written > 0 else {
                if written < 0 { logger.error("write failed: \(String(describing: output.streamError), privacy: .public)") }
                return
            }
            accessoryDiagnostics.bytesSent += written
            outOffset += written
            if outOffset == head.count {
                outQueue.removeFirst()
                outOffset = 0
            }
        }
    }

    // MARK: Tick

    private func tick() {
        let now = clock.now
        let output = link.tick(now: now)
        enqueue(output.bytes)
        for command in output.droppedCommands {
            accessoryDiagnostics.commandsUnacked += 1
            note("robot never acked \(command)")
        }
        syncStatus()
        if started, !shuttingDown, connection == nil,
           lastReconnectAttempt.map({ now - $0 >= Self.reconnectInterval }) ?? true {
            connectIfPossible()
        }
        accessoryDiagnostics.packetsDropped = link.droppedPackets
        publishDiagnostics(force: false)
    }

    // MARK: Status and diagnostics

    private func syncStatus() {
        if link.status.connected != accessoryDiagnostics.robotAnswered {
            accessoryDiagnostics.robotAnswered = link.status.connected
            publishDiagnostics(force: true)
        }
        guard link.status != status else { return }
        let old = status
        status = link.status
        if old.kickstand != status.kickstand {
            logger.info("kickstand \(self.status.kickstand.rawValue, privacy: .public)")
        }
        statusBroadcaster.yield(status)
    }

    private func log(_ message: RobotMessage) {
        switch message {
        case let .version(info):
            note("version: hw \(info.hardware) fw \(info.firmware) bl \(info.bootloader) serial \(info.serial)")
            if info.firmware == 0 { note("firmware 0 (bootloader/reduced mode): driving disabled") }
        case let .status(report):
            logger.debug("status: battery \(report.batteryPercent)% pole \(report.polePercent)% kickstand raw \(report.kickstandRaw)")
        case let .debug(text):
            logger.info("robot debug: \(text, privacy: .public)")
        case .kickstandDeployed, .kickstandRetracted, .poleCalibratedTop, .poleCalibratedBottom:
            logger.info("robot event: \(String(describing: message), privacy: .public)")
        case let .travelData(travel):
            logger.debug("travel: left \(travel.left) right \(travel.right)")
        case let .malformed(packet), let .unknown(packet):
            logger.debug("ignored: \(packet.description, privacy: .public)")
        case .ack:
            break
        }
    }

    /// Logs and records a diagnostics event.
    private func note(_ event: String) {
        logger.info("\(event, privacy: .public)")
        accessoryDiagnostics.record(event, at: Date.now.formatted(date: .omitted, time: .standard))
        publishDiagnostics(force: true)
    }

    /// Like `note`, but repeats of the same event are skipped until another one-shot event differs.
    private func noteOnce(_ event: String) {
        guard event != lastOnceEvent else { return }
        lastOnceEvent = event
        note(event)
    }

    private func publishDiagnostics(force: Bool) {
        let now = clock.now
        guard accessoryDiagnostics != publishedDiagnostics else { return }
        guard force || lastDiagnosticsPublish.map({ now - $0 >= Self.diagnosticsInterval }) ?? true else { return }
        lastDiagnosticsPublish = now
        publishedDiagnostics = accessoryDiagnostics
        diagnosticsBroadcaster.yield(accessoryDiagnostics)
    }

    private static func describe(_ a: EAAccessory) -> AccessoryDiagnostics.Accessory {
        AccessoryDiagnostics.Accessory(
            id: a.connectionID,
            name: a.name,
            manufacturer: a.manufacturer,
            modelNumber: a.modelNumber,
            serialNumber: a.serialNumber,
            firmwareRevision: a.firmwareRevision,
            hardwareRevision: a.hardwareRevision,
            protocolStrings: a.protocolStrings,
            isDouble: a.protocolStrings.contains(protocolString)
        )
    }

    private static func infoPlistDeclaresProtocol() -> Bool {
        let declared = Bundle.main.object(forInfoDictionaryKey: "UISupportedExternalAccessoryProtocols") as? [String]
        return declared?.contains(protocolString) ?? false
    }
}

/// Stream delegate. Streams are scheduled on the main run loop, so callbacks arrive on the main
/// thread and are forwarded synchronously (reads must happen inside the callback).
private final class StreamProxy: NSObject, StreamDelegate, @unchecked Sendable {
    private weak var owner: ExternalAccessoryRobot?

    init(owner: ExternalAccessoryRobot) {
        self.owner = owner
    }

    func stream(_ aStream: Stream, handle eventCode: Stream.Event) {
        // Stream isn't Sendable; pass only what the handler needs.
        let isInput = aStream is InputStream
        let error = eventCode == .errorOccurred ? aStream.streamError.map { "\($0)" } : nil
        MainActor.assumeIsolated {
            owner?.handle(eventCode, isInput: isInput, error: error)
        }
    }
}
#endif
