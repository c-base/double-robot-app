/// Limits applied between driver input and the robot.
public struct DriveLimits: Sendable, Equatable {
    /// Output throttle at full input, 0...1.
    public var maxSpeed: Double
    /// Output turn at full input, 0...1.
    public var maxTurn: Double
    /// Slew limit away from zero, in output units per second. Deceleration is immediate.
    public var acceleration: Double
    /// No `drive` from the driver for this long → target zero.
    public var driveTimeout: Duration
    /// No `pole up/down` refresh for this long → pole stop.
    public var poleTimeout: Duration
    /// Ignore drive (and stop) unless the driver's peer connection is `.connected`.
    /// The hub turns this on only when there is a media engine and the setting is on.
    public var requireVideo: Bool

    public init(
        maxSpeed: Double = 0.6, maxTurn: Double = 0.7, acceleration: Double = 3.0,
        driveTimeout: Duration = .milliseconds(400), poleTimeout: Duration = .milliseconds(600),
        requireVideo: Bool = false
    ) {
        self.maxSpeed = maxSpeed
        self.maxTurn = maxTurn
        self.acceleration = acceleration
        self.driveTimeout = driveTimeout
        self.poleTimeout = poleTimeout
        self.requireVideo = requireVideo
    }
}

/// What the robot should be doing right now.
public struct RobotOutputs: Sendable, Equatable {
    public var throttle: Double
    public var turn: Double
    public var pole: PoleAction

    public init(throttle: Double = 0, turn: Double = 0, pole: PoleAction = .stop) {
        self.throttle = throttle
        self.turn = turn
        self.pole = pole
    }

    public static let stopped = RobotOutputs()

    public var isStopped: Bool { throttle == 0 && turn == 0 && pole == .stop }
}

public enum DriveInputResult: Sendable, Equatable {
    case accepted
    /// The sender isn't the driver.
    case notDriver
    /// `requireVideo` is on and the driver's video isn't connected.
    case videoRequired
    /// A delayed hands-free repeat cannot start or reverse motion.
    case expired
    /// An emergency stop is latched: drive and pole moves are ignored until the driver sends a
    /// neutral drive (throttle 0 and turn 0).
    case eStopped
}

/// Driver gate, watchdogs, scaling and slew limiting. Pure; time is passed in. `DriveLoop`
/// calls `tick` at 20 Hz and sends the result to the robot.
///
/// E-STOP latch: `eStop()` (a `stop` from anyone, the app's E-STOP, kickstand deploy) stops
/// everything and latches. While latched, non-neutral `drive` and pole up/down are ignored
/// (`.eStopped`); pole stop is still accepted. The driver re-arms by sending a neutral drive
/// (throttle 0 and turn 0) after the stop, i.e. by releasing the controls. A driver change
/// clears the latch: it stops everything anyway and the new driver starts from fresh input.
public struct DriveSafety: Sendable {
    public typealias Instant = ContinuousClock.Instant

    public var limits: DriveLimits {
        didSet {
            limits.maxSpeed = limits.maxSpeed.clamped(to: 0...1)
            limits.maxTurn = limits.maxTurn.clamped(to: 0...1)
            if !videoOK { videoLost() }
        }
    }
    public private(set) var driver: ClientID?
    public private(set) var driverMediaState: MediaPeerState?
    /// The driver is exempt from `requireVideo` (the iPad's own debug pad).
    public private(set) var driverVideoExempt = false
    /// The last tick's output.
    public private(set) var output = RobotOutputs.stopped
    /// An emergency stop is latched until the driver sends a neutral drive.
    public private(set) var eStopped = false

    private var target: (throttle: Double, turn: Double) = (0, 0)
    private var lastDriveInput: Instant?
    private var poleTarget: PoleAction = .stop
    private var lastPoleInput: Instant?
    private var lastTick: Instant?

    public init(limits: DriveLimits = DriveLimits()) {
        var limits = limits
        limits.maxSpeed = limits.maxSpeed.clamped(to: 0...1)
        limits.maxTurn = limits.maxTurn.clamped(to: 0...1)
        self.limits = limits
    }

    /// `true` if drive input from the driver is currently allowed through.
    public var videoOK: Bool {
        !limits.requireVideo || driverVideoExempt || driverMediaState == .connected
    }

    /// Changes the driver. Always stops everything (handoff stop). A different driver clears the
    /// E-STOP latch.
    public mutating func setDriver(_ id: ClientID?, mediaState: MediaPeerState? = nil, videoExempt: Bool = false) {
        if id != driver { eStopped = false }
        driver = id
        driverMediaState = mediaState
        driverVideoExempt = videoExempt
        allStop()
    }

    /// `client`'s peer connection changed; ignored unless `client` is the driver. Leaving
    /// `.connected` stops driving and the pole when video is required.
    public mutating func updateMedia(_ state: MediaPeerState?, for client: ClientID) {
        guard client == driver else { return }
        driverMediaState = state
        if !videoOK { videoLost() }
    }

    public mutating func drive(
        from id: ClientID, throttle: Double, turn: Double, refreshOnly: Bool = false, now: Instant
    ) -> DriveInputResult {
        guard id == driver, driver != nil else { return .notDriver }
        if eStopped {
            // Only a neutral drive re-arms; anything else may be input from before the stop.
            guard !refreshOnly && throttle == 0 && turn == 0 else { return .eStopped }
            eStopped = false
        }
        guard videoOK else {
            zeroDriveTarget()
            return .videoRequired
        }
        if refreshOnly {
            guard let lastDriveInput, now - lastDriveInput < limits.driveTimeout,
                target.throttle == 0, throttle == 0, target.turn * turn > 0 else { return .expired }
        }
        let t = throttle.isFinite ? throttle.clamped(to: -1...1) : 0
        let r = turn.isFinite ? turn.clamped(to: -1...1) : 0
        target = (t, r)
        lastDriveInput = now
        return .accepted
    }

    /// Pole stop is always accepted from the driver. Up/down are refused while E-STOP is latched
    /// or (with `requireVideo`) while the driver's video is down.
    public mutating func pole(
        from id: ClientID, action: PoleAction, refreshOnly: Bool = false, now: Instant
    ) -> DriveInputResult {
        guard id == driver, driver != nil else { return .notDriver }
        if action != .stop {
            if eStopped { return .eStopped }
            guard videoOK else {
                stopPoleTarget()
                return .videoRequired
            }
            if refreshOnly {
                guard let lastPoleInput, now - lastPoleInput < limits.poleTimeout,
                    poleTarget == action else { return .expired }
            }
        }
        poleTarget = action
        lastPoleInput = action == .stop ? nil : now
        return .accepted
    }

    /// Zero drive and pole stop, effective immediately (no slew).
    public mutating func allStop() {
        zeroDriveTarget()
        stopPoleTarget()
        output = .stopped
    }

    /// `allStop`, then latch: drive and pole moves stay ignored until the driver sends a neutral
    /// drive.
    public mutating func eStop() {
        allStop()
        eStopped = true
    }

    /// Advances to `now` and returns what the robot should do.
    public mutating func tick(now: Instant) -> RobotOutputs {
        let dt: Double
        if let lastTick {
            dt = min(max((now - lastTick).seconds, 0), 0.1)
        } else {
            dt = 0.05
        }
        lastTick = now

        if let last = lastDriveInput, now - last >= limits.driveTimeout { zeroDriveTarget() }
        if lastDriveInput == nil || driver == nil || !videoOK { target = (0, 0) }
        if poleTarget != .stop, lastPoleInput.map({ now - $0 >= limits.poleTimeout }) ?? true {
            stopPoleTarget()
        }
        if driver == nil || !videoOK || eStopped { stopPoleTarget() }

        let step = limits.acceleration * dt
        output = RobotOutputs(
            throttle: Self.slew(from: output.throttle, to: target.throttle * limits.maxSpeed, step: step),
            turn: Self.slew(from: output.turn, to: target.turn * limits.maxTurn, step: step),
            pole: poleTarget
        )
        return output
    }

    private mutating func videoLost() {
        zeroDriveTarget()
        stopPoleTarget()
        output.pole = .stop
    }

    private mutating func stopPoleTarget() {
        poleTarget = .stop
        lastPoleInput = nil
    }

    private mutating func zeroDriveTarget() {
        target = (0, 0)
        lastDriveInput = nil
        output.throttle = 0
        output.turn = 0
    }

    /// Moves `current` toward `desired`: magnitude decreases (including a sign change, which
    /// passes through zero) are immediate; increases are limited to `step`.
    static func slew(from current: Double, to desired: Double, step: Double) -> Double {
        if desired == 0 { return 0 }
        var current = current
        if current != 0 && (current < 0) != (desired < 0) { current = 0 }
        if abs(desired) <= abs(current) { return desired }
        let sign: Double = desired < 0 ? -1 : 1
        return sign * min(abs(desired), abs(current) + step)
    }
}

extension Duration {
    var seconds: Double {
        let (s, atto) = components
        return Double(s) + Double(atto) / 1e18
    }
}
