/// The DRCom link state machine, without I/O or a clock: time comes in as `now`, bytes to write
/// come out as return values. Use one per connection.
///
/// - Our type-2 packets are kept until the robot acks them (matched by command + checksum),
///   resent every `retryInterval`, and dropped after `maxSends` sends.
/// - Robot type-2 packets are acked in `receive`'s `reply`.
/// - Acks are consumed here and never returned as messages.
/// - Sending a command cancels pending retransmits of the same command and of its group
///   (pole up/down/stop/speed, kickstand deploy/retract, travel data start/stop), so a late
///   retry can't undo a newer command. This includes fire-and-forget commands (`poleSpeed`).
public struct DRSession: Sendable {
    public typealias Instant = ContinuousClock.Instant

    /// SDK values: resend every 250 ms, 12 sends in total (3 s until a command is given up).
    public static let defaultRetryInterval: Duration = .milliseconds(250)
    public static let defaultMaxSends = 12

    public let retryInterval: Duration
    public let maxSends: Int

    /// Firmware from the last version message; selects the travel data format.
    public private(set) var firmware: UInt8?

    private var decoder = DRDecoder()
    private var pending: [Pending] = []

    private struct Pending: Sendable {
        var command: RobotCommand
        var packet: DRPacket
        var wire: [UInt8]
        var firstSent: Instant
        var lastSent: Instant
        var sends: Int
    }

    public init(retryInterval: Duration = defaultRetryInterval, maxSends: Int = defaultMaxSends) {
        self.retryInterval = retryInterval
        self.maxSends = max(1, maxSends)
    }

    /// Commands still waiting for the robot's ack, oldest first.
    public var pendingCommands: [RobotCommand] { pending.map(\.command) }

    /// Incoming packets the decoder threw away (bad checksum, ack type or length).
    public var droppedPackets: Int { decoder.droppedPackets }

    /// Valid packets received so far, acks included: the robot's sign of life.
    public private(set) var packetsReceived = 0

    /// Encodes `command` and, if it wants an ack, tracks it for retransmission.
    /// Returns the bytes to write now.
    public mutating func send(_ command: RobotCommand, now: Instant) -> [UInt8] {
        let packet = command.packet
        let wire = packet.encoded()
        if let group = command.exclusionGroup {
            pending.removeAll { $0.command.exclusionGroup == group }
        }
        guard packet.ack == .request else { return wire }
        let key = packet.checksum
        pending.removeAll { $0.packet.command == packet.command && $0.packet.checksum == key }
        pending.append(Pending(command: command, packet: packet, wire: wire, firstSent: now, lastSent: now, sends: 1))
        return wire
    }

    /// Decodes `bytes` (any chunk of the incoming stream). Returns the decoded messages (acks
    /// excluded) and the ack replies to write back.
    public mutating func receive(_ bytes: some Sequence<UInt8>) -> (messages: [RobotMessage], reply: [UInt8]) {
        var messages: [RobotMessage] = []
        var reply: [UInt8] = []
        for packet in decoder.push(bytes) {
            packetsReceived += 1
            if packet.ack == .request {
                reply += packet.ackReply().encoded()
            }
            let message = RobotMessage(packet, firmware: firmware)
            switch message {
            case let .ack(command, checksum):
                pending.removeAll { $0.packet.command == command && $0.packet.checksum == checksum }
            case let .version(info):
                firmware = info.firmware
                messages.append(message)
            default:
                messages.append(message)
            }
        }
        return (messages, reply)
    }

    /// Call often (every 50 ms is plenty). Returns retransmissions to write, and the commands
    /// given up on because the robot never acked them.
    public mutating func tick(now: Instant) -> (bytes: [UInt8], dropped: [RobotCommand]) {
        var bytes: [UInt8] = []
        var dropped: [RobotCommand] = []
        let retryInterval = retryInterval, maxSends = maxSends
        pending.removeAll { p in
            let retransmits = p.command.isIdempotent
            let expired = retransmits
                ? p.sends >= maxSends && now - p.lastSent >= retryInterval
                : now - p.firstSent >= retryInterval * maxSends
            if expired { dropped.append(p.command) }
            return expired
        }
        for i in pending.indices where pending[i].command.isIdempotent && now - pending[i].lastSent >= retryInterval {
            bytes += pending[i].wire
            pending[i].lastSent = now
            pending[i].sends += 1
        }
        return (bytes, dropped)
    }
}
