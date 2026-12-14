import Testing
@testable import DoubleProtocol

/// Hardware capture from c-base/double-robot-rs (see docs/research/double-protocol.md):
/// ack for the version request, version reply, status reply.
let hardwareCapture: [UInt8] = [
    0x00, 0x00, 0x01, 0x00, 0x01, 0x07, 0x01, 0x03, 0x01, 0x25, 0x01, 0x2d, 0x01, 0x5c,
    0x00, 0x00, 0x01, 0x00, 0x01, 0x12, 0x01, 0x02, 0x01, 0x26, 0x01, 0x04, 0x01, 0x16, 0x01, 0x03,
    0x01, 0x31, 0x01, 0x30, 0x01, 0x2d, 0x01, 0x30, 0x01, 0x30, 0x01, 0x34, 0x01, 0x39, 0x01, 0x38,
    0x01, 0x32, 0x01, 0x1c,
    0x00, 0x00, 0x01, 0x00, 0x01, 0x15, 0x01, 0x02, 0x01, 0x20, 0x01, 0x18, 0x01, 0x00, 0x01, 0x01,
    0x01, 0x01, 0x01, 0x01, 0x01, 0x00, 0x01, 0x00, 0x01, 0x00, 0x01, 0x00, 0x01, 0x00, 0x01, 0x00,
    0x01, 0x00, 0x01, 0x00, 0x01, 0x01, 0x01, 0x00, 0x01, 0x53,
]

let versionData: [UInt8] = [0x04, 0x16, 0x03, 0x31, 0x30, 0x2d, 0x30, 0x30, 0x34, 0x39, 0x38, 0x32]
let statusData: [UInt8] = [0x18, 0x00, 0x01, 0x01, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x01, 0x00]

@Suite struct DRComTests {
    @Test func encodesStatusRequest() {
        #expect(DRPacket(ack: .fireAndForget, command: 0x1f).encoded()
            == [0x00, 0x00, 0x01, 0x00, 0x01, 0x06, 0x01, 0x01, 0x01, 0x1f, 0x01, 0x26])
    }

    @Test func encodesVersionRequest() {
        #expect(DRPacket(ack: .request, command: 0x25).encoded()
            == [0x00, 0x00, 0x01, 0x00, 0x01, 0x06, 0x01, 0x02, 0x01, 0x25, 0x01, 0x2d])
    }

    @Test func encodedLengthIsTwicePacketLength() {
        let packet = DRPacket(ack: .request, command: 0x26, data: versionData)
        #expect(packet.length == 18)
        #expect(packet.encoded().count == 36)
        #expect(packet.checksum == 0x1c)
    }

    @Test func decodesHardwareCapture() throws {
        var whole = DRDecoder()
        let ps = whole.push(hardwareCapture)
        try #require(ps.count == 3)
        #expect(ps[0] == DRPacket(ack: .ack, command: 0x25, data: [0x2d]))
        #expect(ps[1] == DRPacket(ack: .request, command: 0x26, data: versionData))
        #expect(ps[2] == DRPacket(ack: .request, command: 0x20, data: statusData))
        #expect(whole.droppedPackets == 0)

        // Same stream split at every possible point, including mid-pair.
        for split in 1..<hardwareCapture.count {
            var d = DRDecoder()
            let chunked = d.push(hardwareCapture[..<split]) + d.push(hardwareCapture[split...])
            #expect(chunked == ps, "split at \(split)")
        }

        // And byte by byte.
        var d = DRDecoder()
        #expect(hardwareCapture.compactMap { d.push($0) } == ps)
    }

    @Test func roundTripsEncodedPackets() {
        let packets = [
            DRPacket(ack: .fireAndForget, command: 0x05, data: [190, 63]),
            DRPacket(ack: .request, command: 0x29),
            DRPacket(ack: .ack, command: 0x20, data: [0x53]),
            DRPacket(ack: .request, command: 0x12, data: Array(repeating: 0, count: 40)),
        ]
        var d = DRDecoder()
        #expect(d.push(packets.flatMap { $0.encoded() }) == packets)
    }

    @Test func zeroValueBeforeNextPacketDoesNotConfuseSync() {
        // A 0x00 checksum puts a `00` value right before the next packet's `00 00`, giving three
        // zeros in a row. 0x00 data bytes are followed by a `01` marker and are harmless.
        let zeroData = DRPacket(ack: .fireAndForget, command: 0x40, data: [0x00])
        let zeroChecksum = DRPacket(ack: .fireAndForget, command: 0xf9)
        #expect(zeroChecksum.checksum == 0)
        let next = DRPacket(ack: .fireAndForget, command: 0x1f)
        var d = DRDecoder()
        let stream = zeroData.encoded() + zeroChecksum.encoded() + next.encoded()
        #expect(d.push(stream) == [zeroData, zeroChecksum, next])
    }

    @Test func dropsBadChecksumAndResyncs() {
        var bad = DRPacket(ack: .request, command: 0x20, data: statusData).encoded()
        bad[bad.count - 1] &+= 1
        let good = DRPacket(ack: .fireAndForget, command: 0x1f)
        var d = DRDecoder()
        #expect(d.push(bad + good.encoded()) == [good])
        #expect(d.droppedPackets == 1)
    }

    @Test func dropsUnknownAckType() {
        // len 6, ack 9, cmd 1f, checksum 0x2e
        let wire: [UInt8] = [0x00, 0x00, 0x01, 0x00, 0x01, 0x06, 0x01, 0x09, 0x01, 0x1f, 0x01, 0x2e]
        var d = DRDecoder()
        #expect(d.push(wire).isEmpty)
        #expect(d.droppedPackets == 1)
    }

    @Test func dropsImpossibleLengths() {
        let tooShort: [UInt8] = [0x00, 0x00, 0x01, 0x00, 0x01, 0x05, 0x01, 0x01, 0x01, 0x1f, 0x01, 0x25]
        let tooLong: [UInt8] = [0x00, 0x00, 0x01, 0xff, 0x01, 0xff]
        let good = DRPacket(ack: .fireAndForget, command: 0x1f)
        var d = DRDecoder()
        #expect(d.push(tooShort + tooLong + good.encoded()) == [good])
        #expect(d.droppedPackets == 2)
    }

    @Test func ignoresGarbageBeforeSync() {
        let good = DRPacket(ack: .ack, command: 0x25, data: [0x2d])
        var d = DRDecoder()
        #expect(d.push([0x01, 0x07, 0x01, 0x03, 0x55] + good.encoded()) == [good])
    }

    @Test func truncatedPacketIsAbandonedOnNextSync() {
        let partial = Array(DRPacket(ack: .request, command: 0x26, data: versionData).encoded().prefix(15))
        let good = DRPacket(ack: .fireAndForget, command: 0x1f)
        var d = DRDecoder()
        #expect(d.push(partial + good.encoded()) == [good])
    }

    @Test func ackReplyEchoesChecksum() {
        let version = DRPacket(ack: .request, command: 0x25)
        #expect(version.ackReply() == DRPacket(ack: .ack, command: 0x25, data: [0x2d]))
    }

    @Test(arguments: [
        (0.0, 127), (0.5, 190), (-0.5, 63), (1, 254), (-1, 1), (5, 254), (-5, 1),
        (0.001, 127), (-0.001, 126), (.infinity, 254), (-.infinity, 1), (.nan, 127),
    ] as [(Double, UInt8)])
    func axisBytes(value: Double, byte: UInt8) {
        #expect(axisByte(value) == byte)
    }

    @Test func hexStrings() {
        #expect(hexString([0x00, 0x0f, 0xa0, 0xff]) == "00 0f a0 ff")
        #expect(hexString([]) == "")
        #expect(DRPacket(ack: .ack, command: 0x25, data: [0x2d]).description == "DRPacket(ack: 3, cmd: 0x25, data: [2d])")
    }
}
