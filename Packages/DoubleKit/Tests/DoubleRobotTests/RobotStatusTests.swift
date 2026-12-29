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
            poleHeight: 0.25, poleSample: 42, firmware: "22", serial: "10-004982", hardwareVersion: "4"
        )
        let decoded = try JSONDecoder().decode(RobotStatus.self, from: JSONEncoder().encode(status))
        #expect(decoded == status)
    }

    @Test func kickstandRawValuesMatchSchema() {
        #expect(KickstandState.allCases.map(\.rawValue) == ["unknown", "deployed", "retracted", "deploying", "retracting"])
    }
}
