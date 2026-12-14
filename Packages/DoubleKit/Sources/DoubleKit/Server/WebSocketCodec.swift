import Foundation

// RFC 6455 framing. Pure value types: `WSFrameDecoder` splits bytes into frames,
// `WSMessageAssembler` turns frames into messages (reassembling fragments), and
// `WSFrameEncoder` writes frames. `WSReader` combines decoder and assembler.

public enum WSOpcode: UInt8, Sendable {
    case continuation = 0x0, text = 0x1, binary = 0x2, close = 0x8, ping = 0x9, pong = 0xA

    public var isControl: Bool { rawValue & 0x8 != 0 }
}

public struct WSFrame: Sendable, Equatable {
    public var fin: Bool
    public var opcode: WSOpcode
    public var payload: [UInt8]

    public init(fin: Bool = true, opcode: WSOpcode, payload: [UInt8]) {
        self.fin = fin
        self.opcode = opcode
        self.payload = payload
    }
}

public enum WSError: Error, Sendable, Equatable {
    case protocolError(String)
    case tooLarge
    case invalidUTF8
    case unsupportedData

    /// The close code to send for this error.
    public var closeCode: UInt16 {
        switch self {
        case .protocolError: WSCloseCode.protocolError
        case .tooLarge: WSCloseCode.messageTooBig
        case .invalidUTF8: WSCloseCode.invalidData
        case .unsupportedData: WSCloseCode.unsupportedData
        }
    }
}

public enum WSCloseCode {
    public static let normal: UInt16 = 1000
    public static let goingAway: UInt16 = 1001
    public static let protocolError: UInt16 = 1002
    public static let unsupportedData: UInt16 = 1003
    public static let invalidData: UInt16 = 1007
    public static let policyViolation: UInt16 = 1008
    public static let messageTooBig: UInt16 = 1009
    public static let internalError: UInt16 = 1011

    /// Codes a peer may send in a close frame (RFC 6455 section 7.4).
    static func isValidReceived(_ code: UInt16) -> Bool {
        switch code {
        case 1000...1003, 1007...1011, 3000...4999: true
        default: false
        }
    }
}

/// Splits a byte stream into frames and unmasks them. Frames from browsers must be masked
/// (`requireMask`, the default); a client-side decoder sets it to `false`.
public struct WSFrameDecoder: Sendable {
    public let maxPayload: Int
    public let requireMask: Bool
    private var buffer: [UInt8] = []
    private var start = 0

    public init(maxPayload: Int = 65_536, requireMask: Bool = true) {
        self.maxPayload = maxPayload
        self.requireMask = requireMask
    }

    public mutating func append(_ bytes: some Sequence<UInt8>) {
        if start > 0 && start == buffer.count {
            buffer.removeAll(keepingCapacity: true)
            start = 0
        }
        buffer.append(contentsOf: bytes)
    }

    /// The next complete frame, or `nil` if more bytes are needed.
    public mutating func next() throws(WSError) -> WSFrame? {
        let available = buffer.count - start
        guard available >= 2 else { return nil }
        let b0 = buffer[start], b1 = buffer[start + 1]
        guard b0 & 0x70 == 0 else { throw .protocolError("reserved bits set") }
        guard let opcode = WSOpcode(rawValue: b0 & 0x0F) else { throw .protocolError("unknown opcode") }
        let fin = b0 & 0x80 != 0
        let masked = b1 & 0x80 != 0
        if requireMask && !masked { throw .protocolError("unmasked client frame") }

        var header = 2
        var length = Int(b1 & 0x7F)
        if length == 126 {
            guard available >= 4 else { return nil }
            length = Int(buffer[start + 2]) << 8 | Int(buffer[start + 3])
            header = 4
        } else if length == 127 {
            guard available >= 10 else { return nil }
            guard buffer[start + 2] & 0x80 == 0 else { throw .protocolError("length high bit set") }
            var value: UInt64 = 0
            for i in 2..<10 { value = value << 8 | UInt64(buffer[start + i]) }
            guard value <= UInt64(maxPayload) else { throw .tooLarge }
            length = Int(value)
            header = 10
        }
        if opcode.isControl {
            guard fin else { throw .protocolError("fragmented control frame") }
            guard length <= 125 else { throw .protocolError("control frame too long") }
        }
        guard length <= maxPayload else { throw .tooLarge }

        let maskLength = masked ? 4 : 0
        guard available >= header + maskLength + length else { return nil }
        let payloadStart = start + header + maskLength
        var payload = Array(buffer[payloadStart..<(payloadStart + length)])
        if masked {
            let m0 = buffer[start + header], m1 = buffer[start + header + 1]
            let m2 = buffer[start + header + 2], m3 = buffer[start + header + 3]
            let mask = [m0, m1, m2, m3]
            for i in payload.indices { payload[i] ^= mask[i & 3] }
        }
        start = payloadStart + length
        if start == buffer.count {
            buffer.removeAll(keepingCapacity: true)
            start = 0
        } else if start > 65_536 {
            buffer.removeFirst(start)
            start = 0
        }
        return WSFrame(fin: fin, opcode: opcode, payload: payload)
    }
}

/// Writes frames. Server frames are never masked; pass `mask` only to act as a client (tests).
public enum WSFrameEncoder {
    public static func encode(
        _ opcode: WSOpcode, _ payload: some Collection<UInt8>, fin: Bool = true, mask: [UInt8]? = nil
    ) -> [UInt8] {
        let count = payload.count
        var out: [UInt8] = []
        out.reserveCapacity(count + 14)
        out.append((fin ? 0x80 : 0) | opcode.rawValue)
        let maskBit: UInt8 = mask == nil ? 0 : 0x80
        if count < 126 {
            out.append(maskBit | UInt8(count))
        } else if count <= 0xFFFF {
            out += [maskBit | 126, UInt8(count >> 8), UInt8(count & 0xFF)]
        } else {
            out.append(maskBit | 127)
            for shift in stride(from: 56, through: 0, by: -8) { out.append(UInt8((UInt64(count) >> UInt64(shift)) & 0xFF)) }
        }
        if let mask {
            precondition(mask.count == 4, "mask must be 4 bytes")
            out += mask
            for (i, byte) in payload.enumerated() { out.append(byte ^ mask[i & 3]) }
        } else {
            out += payload
        }
        return out
    }

    public static func text(_ string: String) -> [UInt8] { encode(.text, Array(string.utf8)) }

    public static func close(code: UInt16, reason: String = "") -> [UInt8] {
        encode(.close, closePayload(code: code, reason: reason))
    }

    public static func closePayload(code: UInt16, reason: String) -> [UInt8] {
        // A control frame payload is at most 125 bytes: 2 for the code, 123 for the reason.
        var reasonBytes = Array(reason.utf8.prefix(123))
        while String(bytes: reasonBytes, encoding: .utf8) == nil && !reasonBytes.isEmpty { reasonBytes.removeLast() }
        return [UInt8(code >> 8), UInt8(code & 0xFF)] + reasonBytes
    }
}

/// A complete WebSocket message as seen by the session.
public enum WSMessage: Sendable, Equatable {
    case text(String)
    case ping([UInt8])
    case pong([UInt8])
    /// `code` is `nil` when the close frame had no payload.
    case close(code: UInt16?, reason: String)
}

/// Turns frames into messages: reassembles fragmented text, passes control frames through
/// (they may arrive between fragments), rejects binary data, and validates UTF-8.
public struct WSMessageAssembler: Sendable {
    public let maxMessageBytes: Int
    private var fragments: [UInt8] = []
    private var inMessage = false

    public init(maxMessageBytes: Int = 65_536) {
        self.maxMessageBytes = maxMessageBytes
    }

    public mutating func process(_ frame: WSFrame) throws(WSError) -> WSMessage? {
        switch frame.opcode {
        case .ping:
            return .ping(frame.payload)
        case .pong:
            return .pong(frame.payload)
        case .close:
            return try Self.parseClose(frame.payload)
        case .binary:
            guard !inMessage else { throw .protocolError("new message inside fragmented message") }
            throw .unsupportedData
        case .text:
            guard !inMessage else { throw .protocolError("new message inside fragmented message") }
            if frame.fin { return .text(try Self.decodeText(frame.payload)) }
            guard frame.payload.count <= maxMessageBytes else { throw .tooLarge }
            fragments = frame.payload
            inMessage = true
            return nil
        case .continuation:
            guard inMessage else { throw .protocolError("continuation without a message") }
            guard fragments.count + frame.payload.count <= maxMessageBytes else { throw .tooLarge }
            fragments += frame.payload
            guard frame.fin else { return nil }
            let bytes = fragments
            fragments = []
            inMessage = false
            return .text(try Self.decodeText(bytes))
        }
    }

    private static func decodeText(_ bytes: [UInt8]) throws(WSError) -> String {
        guard let text = String(bytes: bytes, encoding: .utf8) else { throw .invalidUTF8 }
        return text
    }

    private static func parseClose(_ payload: [UInt8]) throws(WSError) -> WSMessage {
        if payload.isEmpty { return .close(code: nil, reason: "") }
        guard payload.count >= 2 else { throw .protocolError("close payload of 1 byte") }
        let code = UInt16(payload[0]) << 8 | UInt16(payload[1])
        guard WSCloseCode.isValidReceived(code) else { throw .protocolError("invalid close code \(code)") }
        guard let reason = String(bytes: payload[2...], encoding: .utf8) else { throw .invalidUTF8 }
        return .close(code: code, reason: reason)
    }
}

/// Decoder plus assembler: feed bytes, pull messages.
public struct WSReader: Sendable {
    private var decoder: WSFrameDecoder
    private var assembler: WSMessageAssembler

    public init(maxMessageBytes: Int = 65_536, requireMask: Bool = true) {
        decoder = WSFrameDecoder(maxPayload: maxMessageBytes, requireMask: requireMask)
        assembler = WSMessageAssembler(maxMessageBytes: maxMessageBytes)
    }

    public mutating func append(_ bytes: some Sequence<UInt8>) { decoder.append(bytes) }

    public mutating func next() throws(WSError) -> WSMessage? {
        while let frame = try decoder.next() {
            if let message = try assembler.process(frame) { return message }
        }
        return nil
    }
}
