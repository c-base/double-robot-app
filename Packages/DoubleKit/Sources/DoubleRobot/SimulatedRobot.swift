import Foundation

/// A believable stand-in for the robot, for the simulator and the Mac dev server.
///
/// - Starts parked (kickstand deployed). Deploy/retract go through `.deploying`/`.retracting`
///   for `kickstandTransition` (1.5 s). Like the real robot it only moves while `.retracted`,
///   but it still records the drive target.
/// - Throttle is halved while the pole is above 50 % (as the SDK does).
/// - The pole moves at `poleRate` and stops at either end.
/// - The battery drains slowly (faster while moving), down to 5 %.
/// - 500 ms drive watchdog.
/// - Status is published on discrete changes (connection, kickstand) at once, and continuous
///   changes (battery, pole; both reported in whole percent like the robot) at most at 2 Hz.
///
/// Time: with `realtime: true` (the default) `start()` runs a 20 Hz loop on the real clock. With
/// `realtime: false` nothing moves until you call `advance(by:)`, which makes tests deterministic.
public actor SimulatedRobot: RobotController {
    /// Position in metres from the start point, heading in radians (0 = the start direction, +x;
    /// counter-clockwise positive, so a +turn drive lowers it). Heading stays in -π...π.
    public struct Pose: Sendable, Equatable {
        public var x: Double
        public var y: Double
        public var heading: Double

        public init(x: Double = 0, y: Double = 0, heading: Double = 0) {
            self.x = x
            self.y = y
            self.heading = heading
        }
    }

    public static let kickstandTransition: Duration = .milliseconds(1500)
    public static let driveWatchdog: Duration = .milliseconds(500)
    public static let publishInterval: Duration = .milliseconds(500)
    public static let tickInterval: Duration = .milliseconds(50)
    /// Full throttle, metres per second (a Double 1 tops out around 0.5 m/s).
    public static let maxSpeed = 0.5
    /// Full turn, radians per second.
    public static let maxTurnRate = Double.pi / 2
    /// Pole travel per second, as a fraction of the full range (bottom to top in 5 s).
    public static let poleRate = 0.2
    /// Battery drain per second while idle and while moving.
    public static let idleDrainRate = 1.0 / 10_000
    public static let movingDrainRate = 3.0 / 10_000

    public private(set) var status: RobotStatus
    /// Last drive target (clamped; zeroed by `stop` and the watchdog), for tests and the debug UI.
    public private(set) var driveTarget: (throttle: Double, turn: Double) = (0, 0)
    /// Current pole motion; turns `.stop` when the pole reaches an end.
    public private(set) var poleAction: PoleAction = .stop
    public private(set) var pose = Pose()
    /// The last `setHeadPower` value; the simulation doesn't use it.
    public private(set) var headPower: Bool?
    /// Simulated time since `init`.
    public private(set) var elapsed: Duration = .zero

    private let realtime: Bool
    private var battery = 0.8
    private var poleHeight = 0.0
    private var kickstandTransitionEnds: Duration?
    private var lastDriveCall: Duration = .zero
    private var lastPublish: Duration?
    private var lastPublished: RobotStatus?
    private var loop: Task<Void, Never>?
    private let broadcaster = Broadcaster<RobotStatus>()

    public init(realtime: Bool = true) {
        self.realtime = realtime
        status = RobotStatus(
            connected: false,
            battery: 0.8,
            kickstand: .deployed,
            poleHeight: 0,
            firmware: "sim",
            serial: "SIM-0001",
            hardwareVersion: "sim"
        )
    }

    deinit {
        loop?.cancel()
        broadcaster.finish()
    }

    // MARK: RobotController

    public func start() async {
        guard !status.connected else { return }
        lastDriveCall = elapsed
        update(force: true) { $0.connected = true }
        if realtime { startLoop() }
    }

    public func shutdown() async {
        await stop()
        loop?.cancel()
        loop = nil
        update(force: true) { $0.connected = false }
    }

    public func drive(throttle: Double, turn: Double) async {
        lastDriveCall = elapsed
        driveTarget = (clamp(throttle), clamp(turn))
    }

    public func pole(_ action: PoleAction) async {
        poleAction = action
    }

    public func deployKickstand() async {
        switch status.kickstand {
        case .deployed, .deploying: return
        default: break
        }
        driveTarget = (0, 0)
        kickstandTransitionEnds = elapsed + Self.kickstandTransition
        update(force: true) { $0.kickstand = .deploying }
    }

    public func retractKickstand() async {
        switch status.kickstand {
        case .retracted, .retracting: return
        default: break
        }
        kickstandTransitionEnds = elapsed + Self.kickstandTransition
        update(force: true) { $0.kickstand = .retracting }
    }

    public func stop() async {
        driveTarget = (0, 0)
        poleAction = .stop
    }

    public func setHeadPower(_ on: Bool) async {
        headPower = on
    }

    public func requestStatus() async {
        publish()
    }

    public func statusUpdates() async -> AsyncStream<RobotStatus> {
        broadcaster.subscribe(current: status)
    }

    // MARK: Simulation

    /// Advances simulated time (in steps of at most `tickInterval`). Nothing moves while not
    /// started, but time and the watchdog still run.
    public func advance(by duration: Duration) {
        var left = duration
        while left > .zero {
            let step = min(left, Self.tickInterval)
            self.step(step)
            left -= step
        }
    }

    private func step(_ dt: Duration) {
        elapsed += dt
        let seconds = Double(dt.components.seconds) + Double(dt.components.attoseconds) * 1e-18

        if elapsed - lastDriveCall >= Self.driveWatchdog {
            driveTarget = (0, 0)
        }
        guard status.connected else { return }

        var kickstand = status.kickstand
        if let ends = kickstandTransitionEnds, elapsed >= ends {
            kickstandTransitionEnds = nil
            kickstand = kickstand == .deploying ? .deployed : .retracted
        }

        var moving = false
        if status.kickstand == .retracted {
            let throttle = poleHeight > 0.5 ? driveTarget.throttle / 2 : driveTarget.throttle
            let speed = throttle * Self.maxSpeed
            let turnRate = -driveTarget.turn * Self.maxTurnRate
            moving = speed != 0 || turnRate != 0
            pose.heading = normalizedAngle(pose.heading + turnRate * seconds)
            pose.x += speed * cos(pose.heading) * seconds
            pose.y += speed * sin(pose.heading) * seconds
        }

        switch poleAction {
        case .up:
            poleHeight = min(poleHeight + Self.poleRate * seconds, 1)
            if poleHeight >= 1 { poleAction = .stop }
            moving = true
        case .down:
            poleHeight = max(poleHeight - Self.poleRate * seconds, 0)
            if poleHeight <= 0 { poleAction = .stop }
            moving = true
        case .stop:
            break
        }

        battery = max(battery - (moving ? Self.movingDrainRate : Self.idleDrainRate) * seconds, 0.05)

        let discrete = kickstand != status.kickstand
        update(force: discrete) {
            $0.kickstand = kickstand
            $0.battery = percent(battery)
            $0.poleHeight = percent(poleHeight)
        }
    }

    private func startLoop() {
        loop?.cancel()
        loop = Task { [weak self] in
            let clock = ContinuousClock()
            var last = clock.now
            while !Task.isCancelled {
                try? await clock.sleep(for: SimulatedRobot.tickInterval)
                let now = clock.now
                guard let self else { return }
                await self.loopStep(now - last)
                last = now
            }
        }
    }

    /// Runs on the loop task: skips the step if `shutdown` cancelled the loop meanwhile.
    private func loopStep(_ dt: Duration) {
        guard !Task.isCancelled else { return }
        advance(by: dt)
    }

    // MARK: Status

    /// Applies `change`; publishes when the status changed and either `force` is set or the last
    /// publish is at least `publishInterval` old.
    private func update(force: Bool, _ change: (inout RobotStatus) -> Void) {
        change(&status)
        guard status != lastPublished else { return }
        if force || lastPublish.map({ elapsed - $0 >= Self.publishInterval }) ?? true {
            publish()
        }
    }

    private func publish() {
        lastPublish = elapsed
        lastPublished = status
        broadcaster.yield(status)
    }

    private func clamp(_ v: Double) -> Double {
        v.isNaN ? 0 : min(max(v, -1), 1)
    }
}

private func percent(_ v: Double) -> Double {
    (v * 100).rounded() / 100
}

private func normalizedAngle(_ a: Double) -> Double {
    var a = a.truncatingRemainder(dividingBy: 2 * .pi)
    if a > .pi { a -= 2 * .pi }
    if a < -.pi { a += 2 * .pi }
    return a
}
