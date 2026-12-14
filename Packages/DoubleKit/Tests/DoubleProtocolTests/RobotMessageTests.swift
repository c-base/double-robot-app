import Testing
@testable import DoubleProtocol

@Suite struct RobotMessageTests {
    @Test func parsesHardwareStatus() throws {
        let message = RobotMessage(DRPacket(ack: .request, command: 0x20, data: statusData), firmware: 22)
        guard case let .status(report) = message else { Issue.record("got \(message)"); return }
        #expect(report.batteryPercent == 24)
        #expect(report.polePercent == 0)
        #expect(report.kickstandRaw == 1)
        #expect(report.kickstand == .deployed)
        #expect(report.robotCharging)
        #expect(report.iPadCharging)
        #expect(!report.fullyCharged)
        #expect(report.raw == statusData)
    }

    @Test func fullyChargedIsByteEight() throws {
        var data = statusData
        data[0] = 100
        data[8] = 1
        let report = try #require(StatusReport(data: data))
        #expect(report.batteryPercent == 100)
        #expect(report.fullyCharged)
        // Shorter than 9 bytes: never fully charged.
        #expect(StatusReport(data: [100, 0, 1, 1, 1, 0, 0, 0])?.fullyCharged == false)
    }

    @Test func robotChargingMeansExactlyOne() {
        #expect(StatusReport(data: [50, 0, 2, 1, 0])?.robotCharging == true)
        #expect(StatusReport(data: [50, 0, 2, 2, 0])?.robotCharging == false)
        #expect(StatusReport(data: [50, 0, 2, 0, 0])?.robotCharging == false)
    }

    @Test func reducedModeStatus() throws {
        // ack type 1, 11 bytes, all zero except the last (firmware 0 robot).
        let data: [UInt8] = [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1]
        guard case let .status(report) = RobotMessage(DRPacket(ack: .fireAndForget, command: 0x20, data: data), firmware: 0) else {
            Issue.record("not a status")
            return
        }
        #expect(report.kickstand == .unknown)
        #expect(!report.robotCharging)
        #expect(!report.fullyCharged)
    }

    @Test func shortStatusIsMalformed() {
        let packet = DRPacket(ack: .request, command: 0x20, data: [1, 2, 3, 4])
        #expect(RobotMessage(packet, firmware: 22) == .malformed(packet))
    }

    @Test(arguments: [
        (UInt8(0), DRKickstand.unknown), (1, .deployed), (2, .retracted), (3, .retracted),
        (4, .deploying), (5, .deploying), (6, .deploying),
        (7, .retracting), (8, .retracting), (9, .retracting), (10, .retracting), (11, .retracting),
        (12, .unknown), (200, .unknown), (255, .unknown),
    ])
    func kickstandMapping(raw: UInt8, state: DRKickstand) {
        #expect(DRKickstand(raw: raw) == state)
    }

    @Test func parsesHardwareVersion() {
        let message = RobotMessage(DRPacket(ack: .request, command: 0x26, data: versionData), firmware: nil)
        #expect(message == .version(VersionInfo(hardware: 4, firmware: 22, bootloader: 3, serial: "10-004982")))
    }

    @Test func versionSerialStopsAtNulAndTrims() {
        let data: [UInt8] = [4, 0, 3] + Array(" 10-1\n".utf8) + [0, 0x41]
        #expect(VersionInfo(data: data)?.serial == "10-1")
        #expect(VersionInfo(data: [4, 22, 3])?.serial == "")
        let short = DRPacket(ack: .request, command: 0x26, data: [4, 22])
        #expect(RobotMessage(short, firmware: nil) == .malformed(short))
    }

    @Test func travelDataFirmware25AndUp() {
        // -100 and +100 thousandths of an inch, negated.
        let data: [UInt8] = [0xff, 0x9c, 0x00, 0x64]
        let message = RobotMessage(DRPacket(ack: .fireAndForget, command: 0x3e, data: data), firmware: 25)
        #expect(message == .travelData(TravelData(left: 0.1, right: -0.1)))
        #expect(TravelData(data: data, firmware: 30) == TravelData(left: 0.1, right: -0.1))
    }

    @Test func travelDataBeforeFirmware25() {
        // Float32 BE 1.5 = 3fc00000, -2.25 = c0100000; both negated.
        let data: [UInt8] = [0x3f, 0xc0, 0x00, 0x00, 0xc0, 0x10, 0x00, 0x00]
        let message = RobotMessage(DRPacket(ack: .fireAndForget, command: 0x3e, data: data), firmware: 22)
        #expect(message == .travelData(TravelData(left: -1.5, right: 2.25)))
    }

    @Test func travelDataWithUnknownFirmwareGuessesByLength() {
        let legacy: [UInt8] = [0x3f, 0xc0, 0x00, 0x00, 0xc0, 0x10, 0x00, 0x00]
        #expect(TravelData(data: legacy, firmware: nil) == TravelData(left: -1.5, right: 2.25))
        #expect(TravelData(data: [0xff, 0x9c, 0x00, 0x64], firmware: nil) == TravelData(left: 0.1, right: -0.1))
    }

    @Test func shortTravelDataIsMalformed() {
        let packet = DRPacket(ack: .fireAndForget, command: 0x3e, data: [0, 0, 0, 0])
        #expect(RobotMessage(packet, firmware: 22) == .malformed(packet))
        let tiny = DRPacket(ack: .fireAndForget, command: 0x3e, data: [0, 0])
        #expect(RobotMessage(tiny, firmware: 25) == .malformed(tiny))
    }

    @Test(arguments: [
        (UInt8(0x0e), RobotMessage.kickstandDeployed), (0x0f, .kickstandRetracted),
        (0x31, .poleCalibratedTop), (0x32, .poleCalibratedBottom),
    ])
    func events(command: UInt8, message: RobotMessage) {
        #expect(RobotMessage(DRPacket(ack: .request, command: command), firmware: 22) == message)
        #expect(RobotMessage(DRPacket(ack: .fireAndForget, command: command), firmware: 22) == message)
    }

    @Test func debugString() {
        let packet = DRPacket(ack: .fireAndForget, command: 0x12, data: Array("bal ok\r\n".utf8) + [0])
        #expect(RobotMessage(packet, firmware: 22) == .debug("bal ok"))
    }

    @Test func acks() {
        #expect(RobotMessage(DRPacket(ack: .ack, command: 0x25, data: [0x2d]), firmware: nil) == .ack(command: 0x25, checksum: 0x2d))
        // An ack is an ack whatever its command, even 0x20.
        #expect(RobotMessage(DRPacket(ack: .ack, command: 0x20, data: [0x53]), firmware: nil) == .ack(command: 0x20, checksum: 0x53))
        let empty = DRPacket(ack: .ack, command: 0x25)
        #expect(RobotMessage(empty, firmware: nil) == .malformed(empty))
    }

    @Test func unknownCommands() {
        for command: UInt8 in [0x02, 0x03, 0x04, 0x08, 0x09, 0x0a, 0x11, 0x14, 0x40] {
            let packet = DRPacket(ack: .fireAndForget, command: command, data: [1, 2])
            #expect(RobotMessage(packet, firmware: 22) == .unknown(packet))
        }
    }
}
