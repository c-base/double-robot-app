// DRCom: the Double robot's serial wire format. See docs/research/double-protocol.md.

public enum AckType: UInt8, Sendable {
    case fireAndForget = 1
    case request = 2
    case ack = 3
}

public struct DRPacket: Sendable, Equatable {
    public var ack: AckType
    public var command: UInt8
    public var data: [UInt8]

    public init(ack: AckType, command: UInt8, data: [UInt8] = []) {
        self.ack = ack
        self.command = command
        self.data = data
    }

    public var checksum: UInt8 {
        let len = UInt16(data.count + 6)
        return ([UInt8(len >> 8), UInt8(len & 0xff), ack.rawValue, command] + data)
            .reduce(0, &+)
    }

    /// Wire form: every raw byte as a pair, `00 xx` for the start byte, `01 xx` for the rest.
    public func encoded() -> [UInt8] {
        let len = UInt16(data.count + 6)
        let raw = [UInt8(len >> 8), UInt8(len & 0xff), ack.rawValue, command] + data + [checksum]
        var wire: [UInt8] = [0x00, 0x00]
        wire.reserveCapacity(raw.count * 2 + 2)
        for b in raw {
            wire.append(0x01)
            wire.append(b)
        }
        return wire
    }

    /// Ack for a type-2 packet received from the robot.
    public func ackReply() -> DRPacket {
        DRPacket(ack: .ack, command: command, data: [checksum])
    }
}

/// 127 + floor(v * 127), clamped 1...254 (computed in Double like the SDK).
public func axisByte(_ v: Double) -> UInt8 {
    let v = v.isNaN ? 0 : v
    return UInt8(min(max(127 + (v * 127).rounded(.down), 1), 254))
}

/// Streaming decoder mirroring -[DCBetty processByte:]. Feed it arbitrary chunks.
public struct DRDecoder: Sendable {
    private var lastByte: UInt8 = 0xff
    private var expectValue = false
    private var state = 0
    private var raw: [UInt8] = []   // len_hi, len_lo, ack, cmd, data...
    private var need = 0

    public init() {}

    public mutating func push(_ bytes: some Sequence<UInt8>) -> [DRPacket] {
        var out: [DRPacket] = []
        for b in bytes {
            if let p = push(b) { out.append(p) }
        }
        return out
    }

    public mutating func push(_ b: UInt8) -> DRPacket? {
        defer { lastByte = b }
        if lastByte == 0 && b == 0 {            // `00 00` = sync; this 00 is the start byte value
            state = 1
            raw = []
            expectValue = false
            return nil
        }
        if !expectValue {                       // marker byte (00 or 01)
            expectValue = true
            return nil
        }
        expectValue = false
        guard state >= 1 else { return nil }
        switch state {
        case 1, 2, 3:                           // len_hi, len_lo, ack
            raw.append(b)
            state += 1
        case 4:                                 // command
            raw.append(b)
            need = (Int(raw[0]) << 8 | Int(raw[1])) - 6
            state = need > 0 ? 5 : 6
            if need < 0 { state = 0 }
        case 5:
            raw.append(b)
            need -= 1
            if need == 0 { state = 6 }
        case 6:
            state = 0
            guard raw.reduce(0, &+) == b, let ack = AckType(rawValue: raw[2]) else { return nil }
            return DRPacket(ack: ack, command: raw[3], data: Array(raw[4...]))
        default:
            state = 0
        }
        return nil
    }
}
