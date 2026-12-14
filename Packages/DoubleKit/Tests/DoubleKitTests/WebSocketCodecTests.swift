import Foundation
import Testing
@testable import DoubleKit

@Suite struct WebSocketCodecTests {
    let mask: [UInt8] = [0x37, 0xFA, 0x21, 0x3D]

    @Test func decodesRFCMaskedHello() throws {
        // RFC 6455 section 5.7: a masked "Hello".
        var decoder = WSFrameDecoder()
        decoder.append([0x81, 0x85, 0x37, 0xFA, 0x21, 0x3D, 0x7F, 0x9F, 0x4D, 0x51, 0x58])
        let frame = try #require(try decoder.next())
        #expect(frame == WSFrame(fin: true, opcode: .text, payload: Array("Hello".utf8)))
        #expect(try decoder.next() == nil)
    }

    @Test func encodesUnmaskedServerFrame() {
        #expect(WSFrameEncoder.text("Hello") == [0x81, 0x05, 0x48, 0x65, 0x6C, 0x6C, 0x6F])
    }

    @Test func rejectsUnmaskedClientFrame() {
        var decoder = WSFrameDecoder()
        decoder.append(WSFrameEncoder.text("Hello"))
        #expect(throws: WSError.protocolError("unmasked client frame")) { try decoder.next() }
    }

    @Test func waitsForPartialFrames() throws {
        let bytes = WSFrameEncoder.encode(.text, Array("partial".utf8), mask: mask)
        var decoder = WSFrameDecoder()
        for byte in bytes.dropLast() {
            decoder.append([byte])
            #expect(try decoder.next() == nil)
        }
        decoder.append([bytes.last!])
        #expect(try decoder.next()?.payload == Array("partial".utf8))
    }

    @Test(arguments: [0, 125, 126, 65_535, 65_536, 200_000])
    func lengthEncodings(length: Int) throws {
        let payload = (0..<length).map { UInt8(truncatingIfNeeded: $0) }
        let bytes = WSFrameEncoder.encode(.text, payload, mask: mask)
        let expectedHeader = length < 126 ? 2 : (length <= 0xFFFF ? 4 : 10)
        #expect(bytes.count == expectedHeader + 4 + length)
        if length >= 126 { #expect(bytes[1] & 0x7F == (length <= 0xFFFF ? 126 : 127)) }

        var decoder = WSFrameDecoder(maxPayload: 1 << 20)
        decoder.append(bytes)
        #expect(try decoder.next()?.payload == payload)

        let server = WSFrameEncoder.encode(.binary, payload)
        var clientDecoder = WSFrameDecoder(maxPayload: 1 << 20, requireMask: false)
        clientDecoder.append(server)
        #expect(try clientDecoder.next() == WSFrame(fin: true, opcode: .binary, payload: payload))
    }

    @Test func rejectsTooLargeBeforeBuffering() {
        var decoder = WSFrameDecoder(maxPayload: 1000)
        // A 64-bit length header announcing 1 MB, without the payload.
        decoder.append([0x81, 0xFF, 0, 0, 0, 0, 0, 0x10, 0, 0])
        #expect(throws: WSError.tooLarge) { try decoder.next() }
    }

    @Test func rejectsReservedBitsAndBadOpcodes() {
        var rsv = WSFrameDecoder()
        rsv.append([0xC1, 0x80, 0, 0, 0, 0])  // RSV1 (compression) set
        #expect(throws: WSError.self) { try rsv.next() }

        var opcode = WSFrameDecoder()
        opcode.append([0x83, 0x80, 0, 0, 0, 0])
        #expect(throws: WSError.self) { try opcode.next() }

        var fragmentedPing = WSFrameDecoder()
        fragmentedPing.append([0x09, 0x80, 0, 0, 0, 0])
        #expect(throws: WSError.self) { try fragmentedPing.next() }
    }

    @Test func reassemblesFragmentsWithInterleavedPing() throws {
        var reader = WSReader()
        reader.append(WSFrameEncoder.encode(.text, Array("Hel".utf8), fin: false, mask: mask))
        reader.append(WSFrameEncoder.encode(.ping, Array("p".utf8), mask: mask))
        reader.append(WSFrameEncoder.encode(.continuation, Array("lo ".utf8), fin: false, mask: mask))
        reader.append(WSFrameEncoder.encode(.continuation, Array("wörld".utf8), fin: true, mask: mask))
        #expect(try reader.next() == .ping(Array("p".utf8)))
        #expect(try reader.next() == .text("Hello wörld"))
        #expect(try reader.next() == nil)
    }

    @Test func fragmentedMessageSizeLimit() {
        var reader = WSReader(maxMessageBytes: 10)
        reader.append(WSFrameEncoder.encode(.text, Array(repeating: 65, count: 8), fin: false, mask: mask))
        reader.append(WSFrameEncoder.encode(.continuation, Array(repeating: 65, count: 8), fin: true, mask: mask))
        #expect(throws: WSError.tooLarge) { try reader.next() }
    }

    @Test func protocolViolations() {
        var stray = WSReader()
        stray.append(WSFrameEncoder.encode(.continuation, [65], mask: mask))
        #expect(throws: WSError.self) { try stray.next() }

        var nested = WSReader()
        nested.append(WSFrameEncoder.encode(.text, [65], fin: false, mask: mask))
        nested.append(WSFrameEncoder.encode(.text, [66], mask: mask))
        #expect(throws: WSError.self) { try nested.next() }

        var binary = WSReader()
        binary.append(WSFrameEncoder.encode(.binary, [1, 2], mask: mask))
        #expect(throws: WSError.unsupportedData) { try binary.next() }
        #expect(WSError.unsupportedData.closeCode == 1003)
    }

    @Test func invalidUTF8() {
        var reader = WSReader()
        reader.append(WSFrameEncoder.encode(.text, [0xC3, 0x28], mask: mask))
        #expect(throws: WSError.invalidUTF8) { try reader.next() }
        #expect(WSError.invalidUTF8.closeCode == 1007)
    }

    @Test func closeFrames() throws {
        var reader = WSReader()
        reader.append(WSFrameEncoder.encode(.close, WSFrameEncoder.closePayload(code: 1001, reason: "bye"), mask: mask))
        #expect(try reader.next() == .close(code: 1001, reason: "bye"))

        var empty = WSReader()
        empty.append(WSFrameEncoder.encode(.close, [], mask: mask))
        #expect(try empty.next() == .close(code: nil, reason: ""))

        var invalid = WSReader()
        invalid.append(WSFrameEncoder.encode(.close, [0x03, 0xED], mask: mask))  // 1005 may not be sent
        #expect(throws: WSError.self) { try invalid.next() }

        #expect(WSFrameEncoder.close(code: 1000) == [0x88, 0x02, 0x03, 0xE8])
        // Close reasons are cut to fit a control frame.
        #expect(WSFrameEncoder.closePayload(code: 1000, reason: String(repeating: "x", count: 300)).count == 125)
    }

    @Test func manyFramesInOneChunk() throws {
        var bytes: [UInt8] = []
        for i in 0..<100 { bytes += WSFrameEncoder.encode(.text, Array("m\(i)".utf8), mask: mask) }
        var reader = WSReader()
        reader.append(bytes)
        for i in 0..<100 { #expect(try reader.next() == .text("m\(i)")) }
        #expect(try reader.next() == nil)
    }
}
