import DoubleProtocol

/// Everything `ExternalAccessoryRobot` does except the I/O: drive scheduling, watchdog, status
/// polling, reliable commands and status mapping. Pure and clock-injected, so it runs in macOS
/// tests and could back any other byte transport.
///
/// Every method returns the bytes to write to the robot, in order.
///
/// Drive rules:
/// - The current target goes out every 200 ms while open, and immediately when it changes
///   (but at most every 50 ms; a change inside that window goes out on the next `tick`).
/// - Watchdog: no `drive` call for 500 ms → target (0, 0).
/// - Until a version reply with firmware > 0 has arrived, only neutral drive packets are sent,
///   and pole up/down and kickstand retract (stand up) aren't sent at all. Pole stop and
///   kickstand deploy (park) always go out: both only ever make the robot safer.
/// - Like the SDK, throttle is halved while the pole is above 50 %.
/// - Opening sends pole stop and a neutral drive right away: whatever the robot was doing when
///   the link dropped (a `stop` while closed can't be sent) ends now.
/// - Silence: no packet from the robot for `replyTimeout` while connected → `status.connected`
///   turns false and the drive target zero (neutral packets only) until it answers again.
/// - Head power is a setting, not a one-shot: it survives `open`/`close` and goes out whenever
///   the robot reports firmware > 0 (after every reconnect), and at once when it changes.
public struct RobotLink: Sendable {
    public typealias Instant = ContinuousClock.Instant

    public static let driveInterval: Duration = .milliseconds(200)
    public static let minDriveInterval: Duration = .milliseconds(50)
    public static let driveWatchdog: Duration = .milliseconds(500)
    public static let statusPollInterval: Duration = .seconds(1)
    /// The version request is re-sent at this interval until a version reply arrives.
    public static let versionRetryInterval: Duration = .seconds(3)
    /// No packet for this long (about three status polls) → `status.connected = false`.
    public static let replyTimeout: Duration = .seconds(3)

    /// What happened during `receive` or `tick`.
    public struct Output: Sendable, Equatable {
        /// Bytes to write to the robot.
        public var bytes: [UInt8] = []
        /// Decoded robot messages (acks excluded), for logging.
        public var messages: [RobotMessage] = []
        /// Reliable commands the robot never acked.
        public var droppedCommands: [RobotCommand] = []
    }

    /// Mapped from the robot's replies. `connected` turns true with the first reply.
    public private(set) var status = RobotStatus.disconnected
    /// The last version reply.
    public private(set) var version: VersionInfo?
    /// The requested drive, after clamping and the watchdog.
    public private(set) var target: (throttle: Double, turn: Double) = (0, 0)
    /// Whether a transport is open (between `open` and `close`).
    public private(set) var isOpen = false
    /// The requested head power (USB port), or nil to leave the robot's as it is.
    public private(set) var headPower: Bool?

    private var session = DRSession()
    private var lastDriveCall: Instant?
    private var lastDriveSent: Instant?
    private var lastStatusRequest: Instant?
    private var lastVersionRequest: Instant?
    private var driveDirty = false
    private var lastReply: Instant?

    public init() {}

    private init(headPower: Bool?) {
        self.headPower = headPower
    }

    /// True once the robot reported firmware > 0 (not bootloader / reduced mode).
    public var canDrive: Bool { (version?.firmware ?? 0) > 0 }

    /// The drive packet the link sends right now: the target, or neutral if driving isn't allowed
    /// (firmware unknown or 0, or the robot went silent).
    public var driveCommand: RobotCommand {
        guard canDrive, status.connected else { return .driveStop }
        let poleHigh = (status.poleHeight ?? 0) > 0.5
        return .drive(throttle: poleHigh ? target.throttle / 2 : target.throttle, turn: target.turn)
    }

    /// Reliable commands still waiting for an ack.
    public var pendingCommands: [RobotCommand] { session.pendingCommands }

    /// Incoming packets dropped by the decoder.
    public var droppedPackets: Int { session.droppedPackets }

    // MARK: Transport lifecycle

    /// A transport opened: starts a fresh session (drive target zero), asks for version, then
    /// status, and sends pole stop and a neutral drive. That drive packet doesn't count for the
    /// rate limit, so a real target can follow at once.
    public mutating func open(now: Instant) -> [UInt8] {
        self = RobotLink(headPower: headPower)
        isOpen = true
        lastVersionRequest = now
        lastStatusRequest = now
        lastDriveCall = now
        return session.send(.requestVersion, now: now) + session.send(.requestStatus, now: now)
            + session.send(.poleStop, now: now) + session.send(.driveStop, now: now)
    }

    /// The transport closed: status becomes `.disconnected` and the drive target zero.
    public mutating func close() {
        self = RobotLink(headPower: headPower)
    }

    // MARK: Commands

    public mutating func drive(throttle: Double, turn: Double, now: Instant) -> [UInt8] {
        lastDriveCall = now
        setTarget(clamp(throttle), clamp(turn))
        guard isOpen, driveDirty, sinceDriveSent(now) >= Self.minDriveInterval else { return [] }
        return sendDrive(now: now)
    }

    /// Up/down only once the robot may move (`canDrive` and answering); stop always.
    public mutating func pole(_ action: PoleAction, now: Instant) -> [UInt8] {
        let command: RobotCommand = switch action {
        case .up: .poleUp
        case .down: .poleDown
        case .stop: .poleStop
        }
        guard action == .stop || canMove else { return [] }
        return send(command, now: now)
    }

    /// Parking is always allowed.
    public mutating func deployKickstand(now: Instant) -> [UInt8] {
        send(.deployKickstand, now: now)
    }

    /// Standing up only once the robot may move (`canDrive` and answering).
    public mutating func retractKickstand(now: Instant) -> [UInt8] {
        guard canMove else { return [] }
        return send(.retractKickstand, now: now)
    }

    /// Target zero, pole stop and a neutral drive packet, right now (no rate limit).
    public mutating func stop(now: Instant) -> [UInt8] {
        setTarget(0, 0)
        guard isOpen else { return [] }
        return sendDrive(now: now) + session.send(.poleStop, now: now)
    }

    /// Sends the current drive packet now, ignoring the rate limit.
    public mutating func sendDriveNow(now: Instant) -> [UInt8] {
        guard isOpen else { return [] }
        return sendDrive(now: now)
    }

    /// Remembers the setting and sends it now if the robot runs firmware > 0 and answers;
    /// otherwise it goes out once it does.
    public mutating func setHeadPower(_ on: Bool, now: Instant) -> [UInt8] {
        headPower = on
        guard canMove else { return [] }
        return sendHeadPower(now: now)
    }

    public mutating func requestStatus(now: Instant) -> [UInt8] {
        guard isOpen else { return [] }
        lastStatusRequest = now
        return session.send(.requestStatus, now: now)
    }

    // MARK: Pumping

    /// Feeds bytes read from the robot.
    public mutating func receive(_ bytes: some Sequence<UInt8>, now: Instant) -> Output {
        guard isOpen else { return Output() }
        let received = session.packetsReceived
        let (messages, reply) = session.receive(bytes)
        if session.packetsReceived != received { lastReply = now }
        var out = Output(bytes: reply, messages: messages)
        for message in messages {
            switch message {
            case let .version(info):
                let couldDrive = canDrive
                version = info
                if canDrive != couldDrive { driveDirty = true }   // send the real target promptly
                status.connected = true
                status.apply(info)
                if canDrive, !couldDrive { out.bytes += sendHeadPower(now: now) }
            case let .status(report):
                status.connected = true
                status.apply(report)
            case .kickstandDeployed, .kickstandRetracted:
                out.bytes += requestStatus(now: now)
            default:
                break
            }
        }
        return out
    }

    /// Call every ~50 ms: watchdog, periodic drive, retransmits, status poll.
    public mutating func tick(now: Instant) -> Output {
        if let lastDriveCall, now - lastDriveCall >= Self.driveWatchdog {
            setTarget(0, 0)
        }
        guard isOpen else { return Output() }
        if status.connected, let lastReply, now - lastReply >= Self.replyTimeout {
            status.connected = false
            setTarget(0, 0)
        }
        var out = Output()
        let sinceSent = sinceDriveSent(now)
        if sinceSent >= Self.driveInterval || (driveDirty && sinceSent >= Self.minDriveInterval) {
            out.bytes += sendDrive(now: now)
        }
        let (retries, dropped) = session.tick(now: now)
        out.bytes += retries
        out.droppedCommands = dropped
        if version == nil, let last = lastVersionRequest, now - last >= Self.versionRetryInterval {
            lastVersionRequest = now
            out.bytes += session.send(.requestVersion, now: now)
        }
        if let last = lastStatusRequest, now - last >= Self.statusPollInterval {
            out.bytes += requestStatus(now: now)
        }
        return out
    }

    // MARK: Private

    /// Pole moves and standing up need a robot that drives and answers.
    private var canMove: Bool { canDrive && status.connected }

    private mutating func send(_ command: RobotCommand, now: Instant) -> [UInt8] {
        guard isOpen else { return [] }
        return session.send(command, now: now)
    }

    private mutating func sendHeadPower(now: Instant) -> [UInt8] {
        guard isOpen, let headPower else { return [] }
        return RobotCommand.headPower(headPower).flatMap { session.send($0, now: now) }
    }

    private mutating func sendDrive(now: Instant) -> [UInt8] {
        lastDriveSent = now
        driveDirty = false
        return session.send(driveCommand, now: now)
    }

    private mutating func setTarget(_ throttle: Double, _ turn: Double) {
        guard throttle != target.throttle || turn != target.turn else { return }
        target = (throttle, turn)
        driveDirty = true
    }

    private func sinceDriveSent(_ now: Instant) -> Duration {
        lastDriveSent.map { now - $0 } ?? .seconds(1_000_000)
    }

    private func clamp(_ v: Double) -> Double {
        v.isNaN ? 0 : min(max(v, -1), 1)
    }
}

extension RobotStatus {
    /// Copies battery, charging, pole and kickstand from a status reply.
    public mutating func apply(_ report: StatusReport) {
        battery = min(Double(report.batteryPercent) / 100, 1)
        charging = report.robotCharging
        fullyCharged = report.fullyCharged
        poleHeight = min(Double(report.polePercent) / 100, 1)
        poleSample = (poleSample ?? 0) + 1
        kickstand = KickstandState(report.kickstand)
    }

    /// Copies firmware, hardware version and serial from a version reply.
    public mutating func apply(_ info: VersionInfo) {
        firmware = String(info.firmware)
        hardwareVersion = String(info.hardware)
        serial = info.serial.isEmpty ? nil : info.serial
    }
}

extension KickstandState {
    public init(_ state: DRKickstand) {
        switch state {
        case .unknown: self = .unknown
        case .deployed: self = .deployed
        case .retracted: self = .retracted
        case .deploying: self = .deploying
        case .retracting: self = .retracting
        }
    }
}
