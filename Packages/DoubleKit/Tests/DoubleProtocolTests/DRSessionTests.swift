import Testing
@testable import DoubleProtocol

private let t0 = ContinuousClock.now

private func ms(_ n: Int) -> ContinuousClock.Instant { t0 + .milliseconds(n) }

private func packets(_ bytes: [UInt8]) -> [DRPacket] {
    var d = DRDecoder()
    return d.push(bytes)
}

private func ack(for command: RobotCommand) -> [UInt8] {
    command.packet.ackReply().encoded()
}

@Suite struct DRSessionTests {
    @Test func fireAndForgetIsNotTracked() {
        var s = DRSession()
        #expect(s.send(.requestStatus, now: t0) == RobotCommand.requestStatus.packet.encoded())
        #expect(s.send(.driveStop, now: t0) == RobotCommand.driveStop.packet.encoded())
        #expect(s.pendingCommands.isEmpty)
        #expect(s.tick(now: ms(10_000)).bytes.isEmpty)
    }

    @Test func reliableCommandIsTrackedUntilAcked() {
        var s = DRSession()
        #expect(s.send(.requestVersion, now: t0) == [0x00, 0x00, 0x01, 0x00, 0x01, 0x06, 0x01, 0x02, 0x01, 0x25, 0x01, 0x2d])
        #expect(s.pendingCommands == [.requestVersion])

        // The hardware ack: len 7, ack 3, cmd 0x25, data [2d].
        let (messages, reply) = s.receive(Array(hardwareCapture.prefix(14)))
        #expect(messages.isEmpty)
        #expect(reply.isEmpty)
        #expect(s.pendingCommands.isEmpty)
        #expect(s.tick(now: ms(1000)).bytes.isEmpty)
    }

    @Test func ackMustMatchCommandAndChecksum() {
        var s = DRSession()
        _ = s.send(.poleUp, now: t0)
        let checksum = RobotCommand.poleUp.packet.checksum
        _ = s.receive(DRPacket(ack: .ack, command: 0x29, data: [checksum &+ 1]).encoded())
        _ = s.receive(DRPacket(ack: .ack, command: 0x2a, data: [checksum]).encoded())
        #expect(s.pendingCommands == [.poleUp])
        _ = s.receive(DRPacket(ack: .ack, command: 0x29, data: [checksum]).encoded())
        #expect(s.pendingCommands.isEmpty)
    }

    @Test func retriesEvery250msThenDropsAfter12Sends() {
        var s = DRSession()
        let wire = RobotCommand.retractKickstand.packet.encoded()
        var sends = s.send(.retractKickstand, now: t0) == wire ? 1 : 0

        #expect(s.tick(now: ms(249)).bytes.isEmpty)
        for n in 1..<12 {
            let out = s.tick(now: ms(n * 250))
            #expect(out.bytes == wire, "retry \(n)")
            #expect(out.dropped.isEmpty)
            if out.bytes == wire { sends += 1 }
            #expect(s.tick(now: ms(n * 250 + 100)).bytes.isEmpty)
        }
        #expect(sends == 12)
        #expect(s.pendingCommands == [.retractKickstand])

        let last = s.tick(now: ms(12 * 250))
        #expect(last.bytes.isEmpty)
        #expect(last.dropped == [.retractKickstand])
        #expect(s.pendingCommands.isEmpty)
        #expect(s.tick(now: ms(20_000)) == ([], []))
    }

    @Test func lateTicksResendOnce() {
        var s = DRSession()
        _ = s.send(.poleDown, now: t0)
        // A tick 2 s late resends once, not eight times.
        #expect(packets(s.tick(now: ms(2000)).bytes) == [RobotCommand.poleDown.packet])
    }

    @Test func customRetryPolicy() {
        var s = DRSession(retryInterval: .milliseconds(500), maxSends: 4)
        _ = s.send(.deployKickstand, now: t0)
        #expect(s.tick(now: ms(499)).bytes.isEmpty)
        #expect(!s.tick(now: ms(500)).bytes.isEmpty)
        #expect(!s.tick(now: ms(1000)).bytes.isEmpty)
        #expect(!s.tick(now: ms(1500)).bytes.isEmpty)
        #expect(s.tick(now: ms(2000)).dropped == [.deployKickstand])
    }

    @Test func newPoleCommandCancelsPendingPoleRetries() {
        var s = DRSession()
        _ = s.send(.poleUp, now: t0)
        _ = s.send(.poleStop, now: ms(100))
        #expect(s.pendingCommands == [.poleStop])
        #expect(s.tick(now: ms(250)).bytes.isEmpty)
        #expect(packets(s.tick(now: ms(350)).bytes) == [RobotCommand.poleStop.packet])
    }

    @Test func fireAndForgetPoleSpeedCancelsPendingPoleRetries() {
        var s = DRSession()
        _ = s.send(.poleUp, now: t0)
        _ = s.send(.poleSpeed(0), now: ms(10))
        #expect(s.pendingCommands.isEmpty)
        // A late poleUp retry would undo the poleSpeed(0).
        #expect(s.tick(now: ms(300)).bytes.isEmpty)
    }

    @Test func countsReceivedPacketsIncludingAcks() {
        var s = DRSession()
        _ = s.send(.poleUp, now: t0)
        _ = s.receive(ack(for: .poleUp) + DRPacket(ack: .request, command: 0x0f).encoded() + [0xff, 0x00])
        #expect(s.packetsReceived == 2)
    }

    @Test func kickstandAndTravelGroups() {
        var s = DRSession()
        _ = s.send(.deployKickstand, now: t0)
        _ = s.send(.startTravelData, now: t0)
        _ = s.send(.poleUp, now: t0)
        _ = s.send(.retractKickstand, now: t0)
        _ = s.send(.stopTravelData, now: t0)
        #expect(s.pendingCommands == [.poleUp, .retractKickstand, .stopTravelData])
    }

    @Test func resendingSameCommandKeepsOneEntry() {
        var s = DRSession()
        _ = s.send(.requestVersion, now: t0)
        _ = s.send(.requestVersion, now: ms(100))
        #expect(s.pendingCommands == [.requestVersion])
        // The retry clock restarted with the second send.
        #expect(s.tick(now: ms(300)).bytes.isEmpty)
        #expect(!s.tick(now: ms(350)).bytes.isEmpty)
    }

    @Test func turnByDegreesIsSentOnceAndNeverRetransmitted() {
        var s = DRSession()
        _ = s.send(.turnByDegrees(90), now: t0)
        #expect(s.pendingCommands == [.turnByDegrees(90)])
        for n in 1..<12 { #expect(s.tick(now: ms(n * 250)).bytes.isEmpty) }
        #expect(s.tick(now: ms(3000)).dropped == [.turnByDegrees(90)])
    }

    @Test func turnByDegreesAckIsMatched() {
        var s = DRSession()
        _ = s.send(.turnByDegrees(90), now: t0)
        _ = s.receive(ack(for: .turnByDegrees(90)))
        #expect(s.pendingCommands.isEmpty)
    }

    @Test func acksRobotRequestsAndReturnsMessages() {
        var s = DRSession()
        let (messages, reply) = s.receive(hardwareCapture)
        #expect(messages == [
            .version(VersionInfo(hardware: 4, firmware: 22, bootloader: 3, serial: "10-004982")),
            .status(StatusReport(data: statusData)!),
        ])
        #expect(packets(reply) == [
            DRPacket(ack: .ack, command: 0x26, data: [0x1c]),
            DRPacket(ack: .ack, command: 0x20, data: [0x53]),
        ])
        #expect(s.firmware == 22)
    }

    @Test func fireAndForgetFromRobotIsNotAcked() {
        var s = DRSession()
        let reducedStatus = DRPacket(ack: .fireAndForget, command: 0x20, data: [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1])
        let (messages, reply) = s.receive(reducedStatus.encoded())
        #expect(messages.count == 1)
        #expect(reply.isEmpty)
    }

    @Test func duplicateRobotPacketsAreAckedEachTime() {
        var s = DRSession()
        let status = DRPacket(ack: .request, command: 0x20, data: statusData).encoded()
        let (messages, reply) = s.receive(status + status)
        #expect(messages.count == 2)
        #expect(messages[0] == messages[1])
        #expect(packets(reply).count == 2)
    }

    @Test func splitStreamGivesSameResultAtEverySplit() {
        var whole = DRSession()
        _ = whole.send(.requestVersion, now: t0)
        let expected = whole.receive(hardwareCapture)
        #expect(whole.pendingCommands.isEmpty)

        for split in 1..<hardwareCapture.count {
            var s = DRSession()
            _ = s.send(.requestVersion, now: t0)
            let a = s.receive(hardwareCapture[..<split])
            let b = s.receive(hardwareCapture[split...])
            #expect(a.messages + b.messages == expected.messages, "split at \(split)")
            #expect(a.reply + b.reply == expected.reply, "split at \(split)")
            #expect(s.pendingCommands.isEmpty)
        }
    }

    @Test func firmwareSelectsTravelFormat() {
        var s = DRSession()
        let travel = DRPacket(ack: .fireAndForget, command: 0x3e, data: [0xff, 0x9c, 0x00, 0x64]).encoded()
        _ = s.receive(DRPacket(ack: .request, command: 0x26, data: [4, 25, 3]).encoded())
        #expect(s.receive(travel).messages == [.travelData(TravelData(left: 0.1, right: -0.1))])

        var old = DRSession()
        _ = old.receive(DRPacket(ack: .request, command: 0x26, data: [4, 22, 3]).encoded())
        let short = DRPacket(ack: .fireAndForget, command: 0x3e, data: [0xff, 0x9c, 0x00, 0x64])
        #expect(old.receive(short.encoded()).messages == [.malformed(short)])
    }

    @Test func countsDroppedPackets() {
        var s = DRSession()
        var bad = RobotCommand.requestStatus.packet.encoded()
        bad[bad.count - 1] = 0
        _ = s.receive(bad)
        #expect(s.droppedPackets == 1)
    }
}
