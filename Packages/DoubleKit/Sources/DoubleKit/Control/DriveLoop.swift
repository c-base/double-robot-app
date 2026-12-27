/// Feeds `DriveSafety` into the robot at a fixed rate (20 Hz by default).
///
/// While someone drives, every tick calls `robot.drive` (zeros included), so the robot's own
/// 500 ms watchdog never fires during normal use. With no driver it sends zero a few times after
/// the last movement, then stays quiet. Pole commands are sent only when they change.
/// `allStop`, `eStop` and driver changes call `robot.stop()` immediately instead of waiting for a
/// tick; a pole stop calls `robot.pole(.stop)` immediately. A tick that was suspended while a stop
/// ran never sends its (now stale) motion after it.
public actor DriveLoop {
    private let robot: any RobotController
    private let interval: Duration
    private var safety: DriveSafety
    private var ticker: Task<Void, Never>?
    private var sentPole: PoleAction = .stop
    private var idleZeroTicks = 0
    /// Bumped by every stop, so a tick that raced with a stop re-sends it.
    private var stopGeneration = 0
    /// Bumped by every stop and every pole stop, so a racing tick doesn't send a stale pole move.
    private var poleGeneration = 0

    public init(robot: any RobotController, limits: DriveLimits = DriveLimits(), interval: Duration = .milliseconds(50)) {
        self.robot = robot
        self.interval = interval
        safety = DriveSafety(limits: limits)
    }

    public var limits: DriveLimits { safety.limits }
    public var outputs: RobotOutputs { safety.output }
    public var driver: ClientID? { safety.driver }
    public var driverMediaState: MediaPeerState? { safety.driverMediaState }
    /// An emergency stop is latched (see `DriveSafety`).
    public var eStopped: Bool { safety.eStopped }

    public func setLimits(_ limits: DriveLimits) {
        safety.limits = limits
    }

    /// Starts ticking. No-op if running.
    public func start() {
        guard ticker == nil else { return }
        let interval = interval
        ticker = Task { [weak self] in
            let clock = ContinuousClock()
            var deadline = clock.now + interval
            while !Task.isCancelled {
                do {
                    try await clock.sleep(until: deadline, tolerance: .milliseconds(5))
                } catch {
                    return
                }
                guard let self else { return }
                await self.tick()
                let now = clock.now
                deadline += interval
                if deadline < now { deadline = now + interval }
            }
        }
    }

    /// Stops ticking and stops the robot.
    public func stop() async {
        ticker?.cancel()
        ticker = nil
        await allStop()
    }

    /// Changes the driver and stops the robot (handoff stop).
    public func setDriver(_ id: ClientID?, mediaState: MediaPeerState? = nil, videoExempt: Bool = false) async {
        safety.setDriver(id, mediaState: mediaState, videoExempt: videoExempt)
        await sendStop()
    }

    /// `client`'s peer connection changed; ignored unless `client` drives.
    public func updateMedia(_ state: MediaPeerState?, for client: ClientID) async {
        let wasOK = safety.videoOK
        safety.updateMedia(state, for: client)
        if wasOK && !safety.videoOK { await sendStop() }
    }

    public func drive(from id: ClientID, throttle: Double, turn: Double, refreshOnly: Bool = false) -> DriveInputResult {
        safety.drive(from: id, throttle: throttle, turn: turn, refreshOnly: refreshOnly, now: .now)
    }

    public func pole(from id: ClientID, action: PoleAction, refreshOnly: Bool = false) async -> DriveInputResult {
        let result = safety.pole(from: id, action: action, refreshOnly: refreshOnly, now: .now)
        // A refused move (video down) also stopped the pole target.
        if action == .stop || result == .videoRequired, result != .notDriver {
            // Always sent: a tick suspended right now may be about to send a move.
            poleGeneration += 1
            sentPole = .stop
            await robot.pole(.stop)
        }
        return result
    }

    /// Zero drive and pole stop now.
    public func allStop() async {
        safety.allStop()
        await sendStop()
    }

    /// `allStop`, latched until the driver sends a neutral drive (see `DriveSafety`).
    public func eStop() async {
        safety.eStop()
        await sendStop()
    }

    private func sendStop() async {
        stopGeneration += 1
        poleGeneration += 1
        sentPole = .stop
        idleZeroTicks = 0
        await robot.stop()
    }

    private func tick() async {
        let generation = stopGeneration
        let poleGen = poleGeneration
        let out = safety.tick(now: .now)
        let moving = out.throttle != 0 || out.turn != 0
        if safety.driver != nil || moving {
            idleZeroTicks = moving ? 0 : idleZeroTicks + 1
            await robot.drive(throttle: out.throttle, turn: out.turn)
        } else if idleZeroTicks < 3 {
            idleZeroTicks += 1
            await robot.drive(throttle: 0, turn: 0)
        }
        // A pole stop that ran during the drive call wins over this tick's (stale) pole output.
        var sentPoleMove = false
        if poleGen == poleGeneration, out.pole != sentPole {
            sentPole = out.pole
            sentPoleMove = out.pole != .stop
            await robot.pole(out.pole)
        }
        // A stop ran while this tick was suspended; make sure it's the last word.
        if generation != stopGeneration, moving || sentPoleMove {
            await robot.stop()
        } else if poleGen != poleGeneration, sentPoleMove {
            await robot.pole(.stop)
        }
    }
}
