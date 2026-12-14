import DoubleProtocol
import Testing
@testable import DoubleRobot

private let t0 = ContinuousClock.now

private func ms(_ n: Int) -> ContinuousClock.Instant { t0 + .milliseconds(n) }

private func packets(_ bytes: [UInt8]) -> [DRPacket] {
    var d = DRDecoder()
    return d.push(bytes)
}

private func drives(_ bytes: [UInt8]) -> [[UInt8]] {
    packets(bytes).filter { $0.command == DRCommandID.drive }.map(\.data)
}

private let versionReply = DRPacket(
    ack: .request, command: 0x26,
    data: [0x04, 0x16, 0x03, 0x31, 0x30, 0x2d, 0x30, 0x30, 0x34, 0x39, 0x38, 0x32]
).encoded()

private func statusReply(battery: UInt8 = 24, pole: UInt8 = 0, kickstand: UInt8 = 1, charging: UInt8 = 1, full: UInt8 = 0) -> [UInt8] {
    DRPacket(ack: .request, command: 0x20, data: [battery, pole, kickstand, charging, 1, 0, 0, 0, full, 0, 0, 0, 0, 1, 0]).encoded()
}

/// An open link that has received the hardware version reply (firmware 22).
private func readyLink(at time: ContinuousClock.Instant = t0) -> RobotLink {
    var link = RobotLink()
    _ = link.open(now: time)
    _ = link.receive(RobotCommand.requestVersion.packet.ackReply().encoded() + versionReply, now: time)
    return link
}

@Suite struct RobotLinkTests {
    @Test func openRequestsVersionThenStatus() {
        var link = RobotLink()
        let bytes = link.open(now: t0)
        #expect(bytes == [
            0x00, 0x00, 0x01, 0x00, 0x01, 0x06, 0x01, 0x02, 0x01, 0x25, 0x01, 0x2d,
            0x00, 0x00, 0x01, 0x00, 0x01, 0x06, 0x01, 0x01, 0x01, 0x1f, 0x01, 0x26,
        ])
        #expect(link.isOpen)
        #expect(!link.status.connected)
        #expect(link.pendingCommands == [.requestVersion])
    }

    @Test func closedLinkSendsNothing() {
        var link = RobotLink()
        #expect(link.drive(throttle: 1, turn: 0, now: t0).isEmpty)
        #expect(link.pole(.up, now: t0).isEmpty)
        #expect(link.deployKickstand(now: t0).isEmpty)
        #expect(link.stop(now: t0).isEmpty)
        #expect(link.requestStatus(now: t0).isEmpty)
        #expect(link.tick(now: ms(1000)) == RobotLink.Output())
        #expect(link.receive(versionReply, now: t0) == RobotLink.Output())
    }

    @Test func versionReplyConnectsAndIsAcked() {
        var link = RobotLink()
        _ = link.open(now: t0)
        let out = link.receive(versionReply, now: t0)
        #expect(packets(out.bytes) == [DRPacket(ack: .ack, command: 0x26, data: [0x1c])])
        #expect(link.status.connected)
        #expect(link.status.firmware == "22")
        #expect(link.status.hardwareVersion == "4")
        #expect(link.status.serial == "10-004982")
        #expect(link.canDrive)
        #expect(link.version?.bootloader == 3)
    }

    @Test func statusReplyMapsToRobotStatus() {
        var link = readyLink()
        let out = link.receive(statusReply(), now: t0)
        #expect(packets(out.bytes) == [DRPacket(ack: .ack, command: 0x20, data: [0x53])])
        #expect(link.status == RobotStatus(
            connected: true, battery: 0.24, charging: true, fullyCharged: false, kickstand: .deployed,
            poleHeight: 0, firmware: "22", serial: "10-004982", hardwareVersion: "4"
        ))

        _ = link.receive(statusReply(battery: 100, pole: 50, kickstand: 9, charging: 0, full: 1), now: t0)
        #expect(link.status.battery == 1)
        #expect(link.status.poleHeight == 0.5)
        #expect(link.status.kickstand == .retracting)
        #expect(!link.status.charging)
        #expect(link.status.fullyCharged)

        // Out-of-range percentages are clamped to 1.
        _ = link.receive(statusReply(battery: 120, pole: 101), now: t0)
        #expect(link.status.battery == 1)
        #expect(link.status.poleHeight == 1)
    }

    @Test func statusAloneConnects() {
        var link = RobotLink()
        _ = link.open(now: t0)
        _ = link.receive(statusReply(), now: t0)
        #expect(link.status.connected)
        #expect(link.status.firmware == nil)
    }

    @Test func drivesNeutralUntilFirmwareKnown() {
        var link = RobotLink()
        _ = link.open(now: t0)
        #expect(drives(link.drive(throttle: 0.5, turn: 0.5, now: t0)) == [[127, 127]])
        _ = link.receive(versionReply, now: ms(10))
        // Same target: nothing right away, but the firmware made it sendable, so the next tick does.
        #expect(drives(link.drive(throttle: 0.5, turn: 0.5, now: ms(20))) == [])
        #expect(drives(link.tick(now: ms(50)).bytes) == [[190, 63]])
    }

    @Test func firmwareZeroNeverDrives() {
        var link = RobotLink()
        _ = link.open(now: t0)
        _ = link.receive(DRPacket(ack: .request, command: 0x26, data: [4, 0, 3]).encoded(), now: t0)
        #expect(link.status.firmware == "0")
        #expect(!link.canDrive)
        #expect(drives(link.drive(throttle: 1, turn: 1, now: t0)) == [[127, 127]])
        #expect(link.driveCommand == .driveStop)
        #expect(drives(link.tick(now: ms(250)).bytes) == [[127, 127]])
    }

    @Test func driveChangeGoesOutImmediately() {
        var link = readyLink()
        #expect(drives(link.drive(throttle: 0.5, turn: 0.5, now: ms(0))) == [[190, 63]])
        // Same target again: nothing extra.
        #expect(link.drive(throttle: 0.5, turn: 0.5, now: ms(60)).isEmpty)
        #expect(drives(link.drive(throttle: -0.5, turn: -0.5, now: ms(120))) == [[63, 190]])
    }

    @Test func driveChangesAreRateLimitedTo20Hz() {
        var link = readyLink()
        #expect(drives(link.drive(throttle: 0.5, turn: 0, now: ms(0))) == [[190, 127]])
        #expect(link.drive(throttle: 1, turn: 0, now: ms(10)).isEmpty)
        #expect(link.drive(throttle: 0.6, turn: 0, now: ms(30)).isEmpty)
        #expect(drives(link.tick(now: ms(40)).bytes) == [])
        #expect(drives(link.tick(now: ms(50)).bytes) == [[203, 127]])
        #expect(drives(link.tick(now: ms(100)).bytes) == [])
    }

    @Test func drivePacketEvery200ms() {
        var link = readyLink()
        _ = link.drive(throttle: 0.5, turn: 0, now: ms(0))
        var sentAt: [Int] = []
        for t in stride(from: 50, through: 1000, by: 50) {
            _ = link.drive(throttle: 0.5, turn: 0, now: ms(t))   // keep the watchdog fed
            if !drives(link.tick(now: ms(t)).bytes).isEmpty { sentAt.append(t) }
        }
        #expect(sentAt == [200, 400, 600, 800, 1000])
    }

    @Test func watchdogZeroesTargetAfter500ms() {
        var link = readyLink()
        _ = link.drive(throttle: 0.5, turn: 0.5, now: ms(0))
        _ = link.tick(now: ms(200))
        _ = link.tick(now: ms(400))
        #expect(link.target == (0.5, 0.5))
        #expect(drives(link.tick(now: ms(450)).bytes) == [])
        #expect(drives(link.tick(now: ms(500)).bytes) == [[127, 127]])
        #expect(link.target == (0, 0))
    }

    @Test func clampsAndIgnoresNaN() {
        var link = readyLink()
        _ = link.drive(throttle: 3, turn: .nan, now: t0)
        #expect(link.target == (1, 0))
    }

    @Test func halvesThrottleWithPoleAboveHalf() {
        var link = readyLink()
        _ = link.receive(statusReply(pole: 60, kickstand: 2), now: t0)
        #expect(drives(link.drive(throttle: 1, turn: 1, now: t0)) == [[190, 1]])
        _ = link.receive(statusReply(pole: 50, kickstand: 2), now: t0)
        #expect(drives(link.tick(now: ms(200)).bytes) == [[254, 1]])
    }

    @Test func stopIsImmediate() {
        var link = readyLink()
        _ = link.drive(throttle: 1, turn: 0, now: ms(0))
        let out = packets(link.stop(now: ms(1)))
        #expect(out == [RobotCommand.driveStop.packet, RobotCommand.poleStop.packet])
        #expect(link.target == (0, 0))
        #expect(link.pendingCommands.contains(.poleStop))
    }

    @Test func poleAndKickstandAreReliable() {
        var link = readyLink()
        #expect(packets(link.pole(.up, now: t0)) == [RobotCommand.poleUp.packet])
        #expect(packets(link.pole(.down, now: t0)) == [RobotCommand.poleDown.packet])
        #expect(packets(link.retractKickstand(now: t0)) == [RobotCommand.retractKickstand.packet])
        #expect(packets(link.deployKickstand(now: t0)) == [RobotCommand.deployKickstand.packet])
        #expect(link.pendingCommands == [.poleDown, .deployKickstand])

        // Retried every 250 ms until acked.
        let retry = packets(link.tick(now: ms(250)).bytes).filter { $0.command != DRCommandID.drive }
        #expect(retry == [RobotCommand.poleDown.packet, RobotCommand.deployKickstand.packet])
        _ = link.receive(RobotCommand.poleDown.packet.ackReply().encoded(), now: ms(260))
        #expect(link.pendingCommands == [.deployKickstand])
    }

    @Test func reportsUnackedCommands() {
        var link = readyLink()
        _ = link.pole(.up, now: t0)
        var dropped: [RobotCommand] = []
        for t in stride(from: 50, through: 3000, by: 50) {
            dropped += link.tick(now: ms(t)).droppedCommands
        }
        #expect(dropped == [.poleUp])
    }

    @Test func pollsStatusEverySecond() {
        var link = readyLink()
        var polls: [Int] = []
        for t in stride(from: 50, through: 3000, by: 50) {
            if packets(link.tick(now: ms(t)).bytes).contains(RobotCommand.requestStatus.packet) { polls.append(t) }
        }
        #expect(polls == [1000, 2000, 3000])
    }

    @Test func kickstandEventRequestsStatus() {
        var link = readyLink()
        let out = link.receive(DRPacket(ack: .request, command: 0x0f).encoded(), now: ms(300))
        #expect(out.messages == [.kickstandRetracted])
        #expect(packets(out.bytes) == [
            DRPacket(ack: .ack, command: 0x0f, data: [DRPacket(ack: .request, command: 0x0f).checksum]),
            RobotCommand.requestStatus.packet,
        ])
        // The poll timer restarted.
        #expect(!packets(link.tick(now: ms(1000)).bytes).contains(RobotCommand.requestStatus.packet))
        #expect(packets(link.tick(now: ms(1300)).bytes).contains(RobotCommand.requestStatus.packet))
    }

    @Test func rerequestsVersionUntilAnswered() {
        var link = RobotLink()
        _ = link.open(now: t0)
        _ = link.receive(RobotCommand.requestVersion.packet.ackReply().encoded(), now: ms(80))
        #expect(!packets(link.tick(now: ms(2950)).bytes).contains(RobotCommand.requestVersion.packet))
        #expect(packets(link.tick(now: ms(3000)).bytes).contains(RobotCommand.requestVersion.packet))
        _ = link.receive(RobotCommand.requestVersion.packet.ackReply().encoded() + versionReply, now: ms(3100))
        let later = (61...200).flatMap { packets(link.tick(now: ms($0 * 50)).bytes) }
        #expect(!later.contains(RobotCommand.requestVersion.packet))
    }

    @Test func closeResetsEverything() {
        var link = readyLink()
        _ = link.receive(statusReply(), now: t0)
        _ = link.drive(throttle: 1, turn: 0, now: t0)
        link.close()
        #expect(link.status == .disconnected)
        #expect(link.target == (0, 0))
        #expect(!link.isOpen)
        #expect(link.version == nil)

        // Reopening starts from scratch: target zero, no firmware.
        _ = link.open(now: ms(100))
        #expect(link.target == (0, 0))
        #expect(!link.canDrive)
    }

    @Test func sendDriveNowIgnoresRateLimit() {
        var link = readyLink()
        _ = link.stop(now: t0)
        #expect(drives(link.sendDriveNow(now: ms(1))) == [[127, 127]])
        #expect(drives(link.sendDriveNow(now: ms(2))) == [[127, 127]])
    }

    @Test(arguments: [
        (DRKickstand.unknown, KickstandState.unknown), (.deployed, .deployed), (.retracted, .retracted),
        (.deploying, .deploying), (.retracting, .retracting),
    ])
    func kickstandStateMapping(raw: DRKickstand, state: KickstandState) {
        #expect(KickstandState(raw) == state)
    }
}
