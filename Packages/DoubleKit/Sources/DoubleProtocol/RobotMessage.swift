/// Kickstand state as the SDK's `DRKickstandState` sees it.
public enum DRKickstand: Sendable, Hashable {
    case unknown, deployed, retracted, deploying, retracting

    /// The robot reports finer phases than the SDK exposes (`lJTI31_2` in `processByte:`):
    /// 1 deployed; 2, 3 retracted; 4...6 deploying; 7...11 retracting; anything else unknown.
    public init(raw: UInt8) {
        switch raw {
        case 1: self = .deployed
        case 2...3: self = .retracted
        case 4...6: self = .deploying
        case 7...11: self = .retracting
        default: self = .unknown
        }
    }
}

/// Status reply, command 0x20. [HW]
public struct StatusReport: Sendable, Hashable {
    /// Robot battery, 0...100 (not clamped; the robot's value as sent).
    public var batteryPercent: UInt8
    /// Pole height, 0 (down) ... 100 (up).
    public var polePercent: UInt8
    /// Raw kickstand phase; see `DRKickstand(raw:)`.
    public var kickstandRaw: UInt8
    /// Data byte 3 == 1.
    public var robotCharging: Bool
    /// Data byte 4 != 0.
    public var iPadCharging: Bool
    /// Data byte 8 != 0, false when the packet is shorter than 9 bytes.
    public var fullyCharged: Bool
    /// The whole payload, including bytes nobody has decoded yet.
    public var raw: [UInt8]

    public var kickstand: DRKickstand { DRKickstand(raw: kickstandRaw) }

    /// Nil when there are fewer than the 5 data bytes the SDK requires.
    public init?(data: [UInt8]) {
        guard data.count >= 5 else { return nil }
        batteryPercent = data[0]
        polePercent = data[1]
        kickstandRaw = data[2]
        robotCharging = data[3] == 1
        iPadCharging = data[4] != 0
        fullyCharged = data.count >= 9 && data[8] != 0
        raw = data
    }
}

/// Version reply, command 0x26. [HW]
public struct VersionInfo: Sendable, Hashable {
    public var hardware: UInt8
    /// 0 means bootloader / reduced mode: don't drive.
    public var firmware: UInt8
    public var bootloader: UInt8
    /// ASCII serial, also the robot's Bluetooth name suffix (e.g. `10-004982`).
    public var serial: String

    public init(hardware: UInt8, firmware: UInt8, bootloader: UInt8, serial: String) {
        self.hardware = hardware
        self.firmware = firmware
        self.bootloader = bootloader
        self.serial = serial
    }

    /// Nil when there are fewer than 3 data bytes.
    public init?(data: [UInt8]) {
        guard data.count >= 3 else { return nil }
        hardware = data[0]
        firmware = data[1]
        bootloader = data[2]
        serial = asciiString(data[3...])
    }
}

/// Wheel travel since the previous report, command 0x3e, in inches. [SDK only]
public struct TravelData: Sendable, Hashable {
    public var left: Double
    public var right: Double

    public init(left: Double, right: Double) {
        self.left = left
        self.right = right
    }

    /// Firmware ≥ 25: `-Int16BE / 1000` per wheel (4 bytes). Older firmware: `-Float32BE` per
    /// wheel (8 bytes). With unknown firmware, 8 or more bytes are read as the old format.
    public init?(data: [UInt8], firmware: UInt8?) {
        let legacy = firmware.map { $0 < 25 } ?? (data.count >= 8)
        if legacy {
            guard data.count >= 8 else { return nil }
            left = -Double(Float(bitPattern: bigEndianUInt32(data, at: 0)))
            right = -Double(Float(bitPattern: bigEndianUInt32(data, at: 4)))
        } else {
            guard data.count >= 4 else { return nil }
            left = -Double(Int16(bitPattern: bigEndianUInt16(data, at: 0))) / 1000
            right = -Double(Int16(bitPattern: bigEndianUInt16(data, at: 2))) / 1000
        }
    }
}

/// A packet from the robot, decoded.
public enum RobotMessage: Sendable, Hashable {
    /// The robot acknowledges one of our type-2 packets. `checksum` is that packet's checksum.
    /// `DRSession` consumes these; they never reach its callers.
    case ack(command: UInt8, checksum: UInt8)
    case status(StatusReport)
    case version(VersionInfo)
    case travelData(TravelData)
    /// Event 0x0e. The SDK requests status when it arrives.
    case kickstandDeployed
    /// Event 0x0f. The SDK requests status when it arrives.
    case kickstandRetracted
    case poleCalibratedTop
    case poleCalibratedBottom
    /// Event 0x12: an ASCII debug line from the controller.
    case debug(String)
    /// A known command with too little data to decode.
    case malformed(DRPacket)
    /// Anything else (0x02, 0x03, 0x04, 0x08...0x0a, 0x11, bootloader replies...). Ignore.
    case unknown(DRPacket)

    /// `firmware` selects the travel data format; pass the last `VersionInfo.firmware` (or nil).
    public init(_ packet: DRPacket, firmware: UInt8?) {
        let data = packet.data
        if packet.ack == .ack {
            self = data.isEmpty ? .malformed(packet) : .ack(command: packet.command, checksum: data[0])
            return
        }
        switch packet.command {
        case DRCommandID.status:
            self = StatusReport(data: data).map(RobotMessage.status) ?? .malformed(packet)
        case DRCommandID.version:
            self = VersionInfo(data: data).map(RobotMessage.version) ?? .malformed(packet)
        case DRCommandID.travelData:
            self = TravelData(data: data, firmware: firmware).map(RobotMessage.travelData) ?? .malformed(packet)
        case DRCommandID.kickstandDeployed:
            self = .kickstandDeployed
        case DRCommandID.kickstandRetracted:
            self = .kickstandRetracted
        case DRCommandID.poleCalibratedTop:
            self = .poleCalibratedTop
        case DRCommandID.poleCalibratedBottom:
            self = .poleCalibratedBottom
        case DRCommandID.debugString:
            self = .debug(asciiString(data[...]))
        default:
            self = .unknown(packet)
        }
    }
}

/// Bytes as text, stopping at the first NUL, trimmed of spaces and newlines.
private func asciiString(_ bytes: ArraySlice<UInt8>) -> String {
    let text = bytes.prefix { $0 != 0 }
    var s = Substring(decoding: text, as: UTF8.self)
    while let c = s.first, c.isWhitespace { s.removeFirst() }
    while let c = s.last, c.isWhitespace { s.removeLast() }
    return String(s)
}

private func bigEndianUInt16(_ d: [UInt8], at i: Int) -> UInt16 {
    UInt16(d[i]) << 8 | UInt16(d[i + 1])
}

private func bigEndianUInt32(_ d: [UInt8], at i: Int) -> UInt32 {
    UInt32(d[i]) << 24 | UInt32(d[i + 1]) << 16 | UInt32(d[i + 2]) << 8 | UInt32(d[i + 3])
}
