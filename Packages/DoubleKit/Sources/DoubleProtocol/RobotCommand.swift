/// DRCom command IDs used by this package, from the SDK disassembly and hardware captures.
///
/// Deliberately missing: `0x01` (request constants), `0x06`/`0x07` (graph data), the balance
/// constant writes and the bootloader commands (`0x13`, `0x15`, `0x17`, `0x19`, `0x1b`). Sending
/// those can tip the robot over or reflash its controller.
public enum DRCommandID {
    // App → robot
    public static let drive: UInt8 = 0x05
    public static let poleSpeed: UInt8 = 0x0b
    public static let deployKickstand: UInt8 = 0x0c
    public static let retractKickstand: UInt8 = 0x0d
    public static let requestStatus: UInt8 = 0x1f
    public static let requestVersion: UInt8 = 0x25
    public static let turnByDegrees: UInt8 = 0x28
    public static let poleUp: UInt8 = 0x29
    public static let poleDown: UInt8 = 0x2a
    public static let poleStop: UInt8 = 0x2b
    public static let startTravelData: UInt8 = 0x3c
    public static let stopTravelData: UInt8 = 0x3d

    // Robot → app
    public static let kickstandDeployed: UInt8 = 0x0e
    public static let kickstandRetracted: UInt8 = 0x0f
    public static let debugString: UInt8 = 0x12
    public static let status: UInt8 = 0x20
    public static let version: UInt8 = 0x26
    public static let poleCalibratedTop: UInt8 = 0x31
    public static let poleCalibratedBottom: UInt8 = 0x32
    public static let travelData: UInt8 = 0x3e
}

/// Everything this app may send to the robot. Only safe commands exist here; there is no way to
/// build a balance-constant or bootloader packet through this type.
public enum RobotCommand: Sendable, Hashable {
    /// `throttle` and `turn` in -1...1 (clamped; NaN = 0). +throttle = forward,
    /// +turn = clockwise seen from above. Fire-and-forget; send it every 200 ms.
    case drive(throttle: Double, turn: Double)
    /// Park: lower the kickstands. The robot stops balancing and ignores drive.
    case deployKickstand
    /// Stand: raise the kickstands. The robot balances and accepts drive.
    case retractKickstand
    /// The robot answers with a status message (0x20).
    case requestStatus
    /// The robot acks, then answers with a version message (0x26).
    case requestVersion
    case poleUp
    case poleDown
    case poleStop
    /// Variable pole speed in -1...1 (SDK `movePoleWithValue:` passes `value / 200`).
    /// [SDK only] Which sign moves the pole up is unverified on hardware.
    case poleSpeed(Double)
    /// Turn in place by whole degrees, sign as in the SDK's `turnByDegrees:`, clamped to ±255.
    /// [SDK only] Direction unverified on hardware. Not idempotent, so `DRSession` sends it once
    /// and never retransmits it.
    case turnByDegrees(Double)
    case startTravelData
    case stopTravelData

    /// The robot's neutral drive packet, `[127, 127]`.
    public static let driveStop = RobotCommand.drive(throttle: 0, turn: 0)

    public var packet: DRPacket {
        switch self {
        case let .drive(throttle, turn):
            // Turn is negated before conversion (-[DRDouble fireDriveTimer]).
            DRPacket(ack: .fireAndForget, command: DRCommandID.drive, data: [axisByte(throttle), axisByte(-turn)])
        case .deployKickstand:
            DRPacket(ack: .request, command: DRCommandID.deployKickstand)
        case .retractKickstand:
            DRPacket(ack: .request, command: DRCommandID.retractKickstand)
        case .requestStatus:
            DRPacket(ack: .fireAndForget, command: DRCommandID.requestStatus)
        case .requestVersion:
            DRPacket(ack: .request, command: DRCommandID.requestVersion)
        case .poleUp:
            DRPacket(ack: .request, command: DRCommandID.poleUp)
        case .poleDown:
            DRPacket(ack: .request, command: DRCommandID.poleDown)
        case .poleStop:
            DRPacket(ack: .request, command: DRCommandID.poleStop)
        case let .poleSpeed(speed):
            DRPacket(ack: .fireAndForget, command: DRCommandID.poleSpeed, data: [axisByte(speed)])
        case let .turnByDegrees(degrees):
            DRPacket(ack: .request, command: DRCommandID.turnByDegrees, data: Self.turnBytes(degrees))
        case .startTravelData:
            DRPacket(ack: .request, command: DRCommandID.startTravelData)
        case .stopTravelData:
            DRPacket(ack: .request, command: DRCommandID.stopTravelData)
        }
    }

    /// Whether resending the same packet is harmless. A lost ack makes `DRSession` resend, and
    /// the robot may then execute the command twice.
    public var isIdempotent: Bool {
        if case .turnByDegrees = self { return false }
        return true
    }

    /// Commands in the same group cancel each other's pending retransmits, so a late retry of
    /// `poleUp` can never arrive after `poleStop`.
    var exclusionGroup: ExclusionGroup? {
        switch self {
        case .poleUp, .poleDown, .poleStop, .poleSpeed: .pole
        case .deployKickstand, .retractKickstand: .kickstand
        case .startTravelData, .stopTravelData: .travelData
        case .drive, .requestStatus, .requestVersion, .turnByDegrees: nil
        }
    }

    enum ExclusionGroup: Sendable { case pole, kickstand, travelData }

    /// `[pos, neg]`: d = floor(degrees); pos = d > 0 ? d : 0, neg = d < 0 ? -d : 0, each 0...255.
    static func turnBytes(_ degrees: Double) -> [UInt8] {
        guard degrees.isFinite else { return [0, 0] }
        let d = min(max(degrees.rounded(.down), -255), 255)
        return d > 0 ? [UInt8(d), 0] : [0, UInt8(-d)]
    }
}
