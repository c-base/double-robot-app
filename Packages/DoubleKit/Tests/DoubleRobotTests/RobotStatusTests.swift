import Foundation
import Testing
@testable import DoubleRobot

@Suite struct RobotStatusTests {
    @Test func encodesUnknownNumbersAsNullAndOmitsUnknownStrings() throws {
        let data = try JSONEncoder().encode(RobotStatus.disconnected)
        let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(object["connected"] as? Bool == false)
        #expect(object["battery"] is NSNull)
        #expect(object["poleHeight"] is NSNull)
        #expect(object["kickstand"] as? String == "unknown")
        #expect(object["firmware"] == nil)
        #expect(object["serial"] == nil)
        #expect(object["hardwareVersion"] == nil)
    }

    @Test func roundTrips() throws {
        let status = RobotStatus(
            connected: true, battery: 0.5, charging: true, fullyCharged: false, kickstand: .retracting,
            poleHeight: 0.25, firmware: "22", serial: "10-004982", hardwareVersion: "4"
        )
        let decoded = try JSONDecoder().decode(RobotStatus.self, from: JSONEncoder().encode(status))
        #expect(decoded == status)
    }

    @Test func kickstandRawValuesMatchSchema() {
        #expect(KickstandState.allCases.map(\.rawValue) == ["unknown", "deployed", "retracted", "deploying", "retracting"])
    }
}

@Suite struct SimulatedRobotTests {
    @Test func statusStreamYieldsCurrentValueFirst() async {
        let robot = SimulatedRobot()
        var updates = await robot.statusUpdates().makeAsyncIterator()
        let first = await updates.next()
        #expect(first?.connected == false)

        await robot.start()
        let second = await updates.next()
        #expect(second?.connected == true)
    }

    @Test func stopZeroesDriveAndPole() async {
        let robot = SimulatedRobot()
        await robot.drive(throttle: 2, turn: -0.5)
        await robot.pole(.up)
        #expect(await robot.driveTarget == (1, -0.5))
        await robot.stop()
        #expect(await robot.driveTarget == (0, 0))
        #expect(await robot.poleAction == .stop)
    }
}
