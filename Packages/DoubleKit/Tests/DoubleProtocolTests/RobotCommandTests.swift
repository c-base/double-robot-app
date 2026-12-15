import Testing
@testable import DoubleProtocol

@Suite struct RobotCommandTests {
    @Test func driveBytesNegateTurn() {
        #expect(RobotCommand.drive(throttle: 0.5, turn: 0.5).packet
            == DRPacket(ack: .fireAndForget, command: 0x05, data: [190, 63]))
        #expect(RobotCommand.drive(throttle: 1, turn: -1).packet.data == [254, 254])
        #expect(RobotCommand.drive(throttle: -1, turn: 1).packet.data == [1, 1])
        #expect(RobotCommand.driveStop.packet.data == [127, 127])
        #expect(RobotCommand.drive(throttle: .nan, turn: 3).packet.data == [127, 1])
    }

    @Test func driveWireBytes() {
        #expect(RobotCommand.drive(throttle: 0.5, turn: 0.5).packet.encoded()
            == [0x00, 0x00, 0x01, 0x00, 0x01, 0x08, 0x01, 0x01, 0x01, 0x05, 0x01, 0xbe, 0x01, 0x3f, 0x01, 0x0b])
    }

    @Test(arguments: [
        (RobotCommand.deployKickstand, AckType.request, UInt8(0x0c)),
        (.retractKickstand, .request, 0x0d),
        (.requestStatus, .fireAndForget, 0x1f),
        (.requestVersion, .request, 0x25),
        (.poleUp, .request, 0x29),
        (.poleDown, .request, 0x2a),
        (.poleStop, .request, 0x2b),
        (.startTravelData, .request, 0x3c),
        (.stopTravelData, .request, 0x3d),
    ])
    func dataLessCommands(command: RobotCommand, ack: AckType, id: UInt8) {
        #expect(command.packet == DRPacket(ack: ack, command: id))
    }

    @Test func statusAndVersionRequestsMatchHardwareVectors() {
        #expect(RobotCommand.requestStatus.packet.encoded()
            == [0x00, 0x00, 0x01, 0x00, 0x01, 0x06, 0x01, 0x01, 0x01, 0x1f, 0x01, 0x26])
        #expect(RobotCommand.requestVersion.packet.encoded()
            == [0x00, 0x00, 0x01, 0x00, 0x01, 0x06, 0x01, 0x02, 0x01, 0x25, 0x01, 0x2d])
    }

    @Test func headPowerMatchesSDKSequence() {
        #expect(RobotCommand.headPower(true).map(\.packet) == [
            DRPacket(ack: .fireAndForget, command: 0x33),
            DRPacket(ack: .fireAndForget, command: 0x3a),
            DRPacket(ack: .request, command: 0x37),
        ])
        #expect(RobotCommand.headPower(false).map(\.packet) == [
            DRPacket(ack: .fireAndForget, command: 0x34),
            DRPacket(ack: .fireAndForget, command: 0x3b),
            DRPacket(ack: .request, command: 0x38),
        ])
    }

    @Test func headPowerOffCancelsPendingOn() {
        var session = DRSession()
        let t = ContinuousClock.now
        for c in RobotCommand.headPower(true) { _ = session.send(c, now: t) }
        #expect(session.pendingCommands == [.headPowerStep(on: true, step: .third)])
        for c in RobotCommand.headPower(false) { _ = session.send(c, now: t) }
        #expect(session.pendingCommands == [.headPowerStep(on: false, step: .third)])
    }

    @Test func poleSpeed() {
        #expect(RobotCommand.poleSpeed(0.5).packet == DRPacket(ack: .fireAndForget, command: 0x0b, data: [190]))
        #expect(RobotCommand.poleSpeed(-2).packet.data == [1])
        #expect(RobotCommand.poleSpeed(0).packet.data == [127])
    }

    @Test(arguments: [
        (90.7, [UInt8(90), 0]), (-45.2, [0, 46]), (0, [0, 0]), (0.5, [0, 0]), (-0.5, [0, 1]),
        (1000, [255, 0]), (-1000, [0, 255]), (.nan, [0, 0]), (.infinity, [0, 0]),
    ])
    func turnByDegrees(degrees: Double, data: [UInt8]) {
        #expect(RobotCommand.turnByDegrees(degrees).packet == DRPacket(ack: .request, command: 0x28, data: data))
    }

    @Test func onlyTurnByDegreesIsNotIdempotent() {
        let all: [RobotCommand] = [
            .drive(throttle: 0, turn: 0), .deployKickstand, .retractKickstand, .requestStatus, .requestVersion,
            .poleUp, .poleDown, .poleStop, .poleSpeed(0), .startTravelData, .stopTravelData,
        ]
        #expect(all.allSatisfy { $0.isIdempotent })
        #expect(!RobotCommand.turnByDegrees(10).isIdempotent)
    }

    @Test func neverBuildsDangerousCommands() {
        let dangerous: Set<UInt8> = [0x01, 0x06, 0x07, 0x13, 0x15, 0x17, 0x19, 0x1b]
        let all: [RobotCommand] = [
            .drive(throttle: 1, turn: 1), .deployKickstand, .retractKickstand, .requestStatus, .requestVersion,
            .poleUp, .poleDown, .poleStop, .poleSpeed(1), .turnByDegrees(90), .startTravelData, .stopTravelData,
        ]
        #expect(all.allSatisfy { !dangerous.contains($0.packet.command) })
    }
}
