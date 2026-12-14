// DRCom: the Double robot's serial wire format. See docs/research/double-protocol.md.

/// The third raw byte of every packet.
public enum AckType: UInt8, Sendable, Hashable {
    /// No acknowledgement wanted.
    case fireAndForget = 1
    /// The receiver must answer with an `.ack` packet carrying this packet's checksum.
    case request = 2
    /// Acknowledges a `.request` packet: same command, data = `[checksum of that packet]`.
    case ack = 3
}

/// One DRCom packet: everything but the start byte, length and checksum, which are derived.
public struct DRPacket: Sendable, Hashable {
    public var ack: AckType
    public var command: UInt8
    public var data: [UInt8]

    public init(ack: AckType, command: UInt8, data: [UInt8] = []) {
        self.ack = ack
        self.command = command
        self.data = data
    }

    /// Value of the length field: the whole raw packet, start byte and checksum included.
    public var length: Int { data.count + 6 }

    /// Sum of the raw bytes after the start byte, mod 256.
    public var checksum: UInt8 {
        header.reduce(0, &+) &+ data.reduce(0, &+)
    }

    /// Wire form: every raw byte as a pair, `00 xx` for the start byte, `01 xx` for the rest.
    public func encoded() -> [UInt8] {
        var wire: [UInt8] = [0x00, 0x00]
        wire.reserveCapacity(length * 2)
        for b in header + data + [checksum] {
            wire.append(0x01)
            wire.append(b)
        }
        return wire
    }

    /// The ack to send for a type-2 packet received from the robot.
    public func ackReply() -> DRPacket {
        DRPacket(ack: .ack, command: command, data: [checksum])
    }

    private var header: [UInt8] {
        let len = UInt16(truncatingIfNeeded: length)
        return [UInt8(len >> 8), UInt8(len & 0xff), ack.rawValue, command]
    }
}

extension DRPacket: CustomStringConvertible {
    public var description: String {
        "DRPacket(ack: \(ack.rawValue), cmd: 0x\(hexByte(command)), data: [\(hexString(data))])"
    }
}

/// `127 + floor(v * 127)`, clamped to 1...254, computed in `Double` like the SDK. NaN counts as 0.
public func axisByte(_ v: Double) -> UInt8 {
    let v = v.isNaN ? 0 : v
    return UInt8(min(max(127 + (v * 127).rounded(.down), 1), 254))
}

/// `"00 00 01 1f"`: bytes as space-separated lowercase hex, for logs.
public func hexString(_ bytes: some Sequence<UInt8>) -> String {
    bytes.map(hexByte).joined(separator: " ")
}

private func hexByte(_ b: UInt8) -> String {
    let s = String(b, radix: 16)
    return b < 0x10 ? "0" + s : s
}

/// Streaming decoder mirroring `-[DCBetty processByte:]`. Feed it arbitrary chunks; packets may be
/// split anywhere, including between the two bytes of a pair.
///
/// `00 00` (marker + start byte) resyncs the decoder from any state. Packets with a bad checksum,
/// an unknown ack type or an impossible length are dropped and counted in `droppedPackets`.
public struct DRDecoder: Sendable {
    /// Longest raw packet accepted. Real packets are under 64 bytes; anything longer is noise.
    public static let maxPacketLength = 1024

    /// Packets thrown away because of a bad checksum, ack type or length.
    public private(set) var droppedPackets = 0

    private var lastByte: UInt8 = 0xff
    private var expectValue = false
    private var state = State.idle
    private var raw: [UInt8] = []   // len_hi, len_lo, ack, cmd, data...
    private var need = 0

    private enum State { case idle, lengthHigh, lengthLow, ack, command, data, checksum }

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
            state = .lengthHigh
            raw.removeAll(keepingCapacity: true)
            expectValue = false
            return nil
        }
        if !expectValue {                       // marker byte (00 or 01)
            expectValue = true
            return nil
        }
        expectValue = false
        switch state {
        case .idle:
            return nil
        case .lengthHigh:
            raw.append(b)
            state = .lengthLow
        case .lengthLow:
            raw.append(b)
            let length = Int(raw[0]) << 8 | Int(raw[1])
            guard (6...Self.maxPacketLength).contains(length) else { return drop() }
            need = length - 6
            state = .ack
        case .ack:
            raw.append(b)
            state = .command
        case .command:
            raw.append(b)
            state = need > 0 ? .data : .checksum
        case .data:
            raw.append(b)
            need -= 1
            if need == 0 { state = .checksum }
        case .checksum:
            state = .idle
            guard raw.reduce(0, &+) == b, let ack = AckType(rawValue: raw[2]) else { return drop() }
            return DRPacket(ack: ack, command: raw[3], data: Array(raw[4...]))
        }
        return nil
    }

    private mutating func drop() -> DRPacket? {
        state = .idle
        droppedPackets += 1
        return nil
    }
}
