/// The robot as seen by the rest of the app. Implementations: `SimulatedRobot` (actor),
/// `ExternalAccessoryRobot` (`@MainActor` class, iOS only).
///
/// Every method is a fire-and-forget command: it returns once the command is queued, not when
/// the robot has acted on it. Results show up in `statusUpdates()`.
///
/// Safety requirements on every implementation:
/// - Run an internal drive watchdog: if `drive` hasn't been called for 500 ms, drive at (0, 0).
///   `DriveLoop` calls `drive` at 20 Hz while anyone is driving, including zeros.
/// - `stop()` must take effect immediately (drive 0 and pole stop), from any state.
/// - `shutdown()` stops the robot before releasing the transport.
/// - Never move while the robot is in bootloader mode (firmware 0).
public protocol RobotController: AnyObject, Sendable {
    /// Connects (or starts looking for) the robot. Safe to call more than once.
    func start() async

    /// Stops the robot, then disconnects. `start()` may be called again afterwards.
    func shutdown() async

    /// Sets the drive target. `throttle` and `turn` are in -1...1 (values outside are clamped):
    /// +throttle = forward, +turn = clockwise seen from above (turn right).
    /// It's a target, not a one-shot: implementations may push it to the robot or let the robot
    /// pull it at its own rate.
    func drive(throttle: Double, turn: Double) async

    /// Moves the pole. `.up` / `.down` keep moving until `.stop` (or the robot's end stop).
    func pole(_ action: PoleAction) async

    /// Lowers the kickstands ("Park"). The robot stops balancing and ignores drive commands.
    func deployKickstand() async

    /// Raises the kickstands ("Stand"). The robot balances and accepts drive commands.
    func retractKickstand() async

    /// All-stop: drive (0, 0) and pole stop, immediately.
    func stop() async

    /// Switches power to the robot's head (its USB port, which charges the iPad) on or off.
    /// A setting: implementations remember it and re-send it after every reconnect.
    /// [SDK only] Untested on hardware.
    func setHeadPower(_ on: Bool) async

    /// Asks the robot for fresh status. The answer arrives through `statusUpdates()`.
    func requestStatus() async

    /// The latest known status.
    var status: RobotStatus { get async }

    /// A new stream for each caller. It yields the current status first, then every change
    /// (consecutive duplicates may be skipped). It finishes when the robot object is released.
    func statusUpdates() async -> AsyncStream<RobotStatus>
}

public enum PoleAction: String, Sendable, Codable, CaseIterable {
    case up, down, stop
}

public enum KickstandState: String, Sendable, Codable, CaseIterable {
    case unknown, deployed, retracted, deploying, retracting
}

/// Robot status. Its JSON form is exactly the `robot` object of the v1 `status` message:
/// `battery` and `poleHeight` encode as `null` when unknown; `firmware`, `serial` and
/// `hardwareVersion` are omitted when unknown.
public struct RobotStatus: Sendable, Equatable, Codable {
    /// A robot accessory is connected and has answered.
    public var connected: Bool
    /// Robot battery level, 0...1.
    public var battery: Double?
    public var charging: Bool
    public var fullyCharged: Bool
    public var kickstand: KickstandState
    /// Pole extension, 0 (down) ... 1 (fully up).
    public var poleHeight: Double?
    /// Advances on each height reading, even when the pole hasn't moved.
    public var poleSample: Int?
    public var firmware: String?
    public var serial: String?
    public var hardwareVersion: String?

    public init(
        connected: Bool = false,
        battery: Double? = nil,
        charging: Bool = false,
        fullyCharged: Bool = false,
        kickstand: KickstandState = .unknown,
        poleHeight: Double? = nil,
        poleSample: Int? = nil,
        firmware: String? = nil,
        serial: String? = nil,
        hardwareVersion: String? = nil
    ) {
        self.connected = connected
        self.battery = battery
        self.charging = charging
        self.fullyCharged = fullyCharged
        self.kickstand = kickstand
        self.poleHeight = poleHeight
        self.poleSample = poleSample
        self.firmware = firmware
        self.serial = serial
        self.hardwareVersion = hardwareVersion
    }

    public static let disconnected = RobotStatus()

    private enum CodingKeys: String, CodingKey {
        case connected, battery, charging, fullyCharged, kickstand, poleHeight, poleSample, firmware, serial, hardwareVersion
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(connected, forKey: .connected)
        try c.encode(battery, forKey: .battery)
        try c.encode(charging, forKey: .charging)
        try c.encode(fullyCharged, forKey: .fullyCharged)
        try c.encode(kickstand, forKey: .kickstand)
        try c.encode(poleHeight, forKey: .poleHeight)
        try c.encodeIfPresent(poleSample, forKey: .poleSample)
        try c.encodeIfPresent(firmware, forKey: .firmware)
        try c.encodeIfPresent(serial, forKey: .serial)
        try c.encodeIfPresent(hardwareVersion, forKey: .hardwareVersion)
    }
}
