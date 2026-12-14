import Foundation
import Testing
@testable import DoubleKit

@Suite struct ContractTests {
    @Test func reExportsRobotTypes() {
        // Compiles only if DoubleKit re-exports DoubleRobot.
        let robot: any RobotController = SimulatedRobot()
        _ = robot
    }

    @Test func clientIDEncodesAsString() throws {
        let data = try JSONEncoder().encode(["id": ClientID("c1")])
        #expect(String(decoding: data, as: UTF8.self) == #"{"id":"c1"}"#)
    }

    @Test func iceCandidateEncodesNulls() throws {
        let candidate = IceCandidate(candidate: "candidate:1 1 udp 1 10.0.0.2 5000 typ host", sdpMid: nil, sdpMLineIndex: nil)
        let data = try JSONEncoder().encode(candidate)
        let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(object["sdpMid"] is NSNull)
        #expect(object["sdpMLineIndex"] is NSNull)
    }

    @Test func iceCandidateDecodesBrowserJSON() throws {
        let json = #"{"candidate":"candidate:1 1 udp 1 10.0.0.2 5000 typ host","sdpMid":"0","sdpMLineIndex":0,"usernameFragment":"abcd"}"#
        let candidate = try JSONDecoder().decode(IceCandidate.self, from: Data(json.utf8))
        #expect(candidate.sdpMid == "0")
        #expect(candidate.sdpMLineIndex == 0)
    }
}
