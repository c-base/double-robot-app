import Foundation
import Testing
@testable import DoubleKit

@Suite struct MessagesTests {
    // MARK: Client → server, from literal schema JSON

    @Test(arguments: [
        (#"{"type":"join","v":1,"clientKey":"k1","name":"Ann","code":"1234","wantControl":true}"#,
         ClientMessage.join(.init(v: 1, clientKey: "k1", name: "Ann", code: "1234", wantControl: true))),
        (#"{"type":"join","v":1,"clientKey":"k2","wantControl":false}"#,
         ClientMessage.join(.init(v: 1, clientKey: "k2", wantControl: false))),
        (#"{"type":"offer","sdp":"v=0\r\n"}"#, ClientMessage.offer(sdp: "v=0\r\n")),
        (#"{"type":"ice","candidate":{"candidate":"candidate:1 1 udp 1 10.0.0.2 5000 typ host","sdpMid":"0","sdpMLineIndex":0}}"#,
         ClientMessage.ice(IceCandidate(candidate: "candidate:1 1 udp 1 10.0.0.2 5000 typ host", sdpMid: "0", sdpMLineIndex: 0))),
        (#"{"type":"ice","candidate":{"candidate":"c","sdpMid":null,"sdpMLineIndex":null}}"#,
         ClientMessage.ice(IceCandidate(candidate: "c", sdpMid: nil, sdpMLineIndex: nil))),
        (#"{"type":"offer","sdp":"v=0","shareCamera":true}"#, ClientMessage.offer(sdp: "v=0", shareCamera: true)),
        (#"{"type":"ice","candidate":null}"#, ClientMessage.ice(nil)),
        (#"{"type":"drive","throttle":0.5,"turn":-0.25}"#, ClientMessage.drive(throttle: 0.5, turn: -0.25)),
        (#"{"type":"drive","throttle":3,"turn":-7}"#, ClientMessage.drive(throttle: 1, turn: -1)),
        (#"{"type":"pole","action":"up"}"#, ClientMessage.pole(.up)),
        (#"{"type":"pole","action":"stop"}"#, ClientMessage.pole(.stop)),
        (#"{"type":"kickstand","action":"deploy"}"#, ClientMessage.kickstand(.deploy)),
        (#"{"type":"kickstand","action":"retract"}"#, ClientMessage.kickstand(.retract)),
        (#"{"type":"returnToText"}"#, ClientMessage.returnToText),
        (#"{"type":"stop"}"#, ClientMessage.stop),
        (#"{"type":"takeControl"}"#, ClientMessage.takeControl),
        (#"{"type":"releaseControl"}"#, ClientMessage.releaseControl),
        (#"{"type":"ping","t":12345.678}"#, ClientMessage.ping(t: 12345.678)),
    ])
    func decodesClientMessages(json: String, expected: ClientMessage) throws {
        #expect(try ClientMessage.decode(json) == expected)
    }

    @Test(arguments: [
        #"{"type":"nope"}"#,
        #"{"type":"displayText","text":"\#(String(repeating: "x", count: 101))"}"#,
        #"{"type":"drive","throttle":"fast","turn":0}"#,
        #"{"type":"drive","throttle":0.1}"#,
        #"{"type":"pole","action":"sideways"}"#,
        #"{"type":"join","v":1,"clientKey":"","wantControl":true}"#,
        #"{"v":1}"#,
        #"not json"#,
        #"[]"#,
    ])
    func rejectsBadClientMessages(json: String) {
        #expect(throws: (any Error).self) { try ClientMessage.decode(json) }
    }

    // MARK: Server → client, compared as JSON objects with literal schema JSON

    private func expectJSON(_ message: ServerMessage, equals literal: String, sourceLocation: SourceLocation = #_sourceLocation) throws {
        let actual = try JSONSerialization.jsonObject(with: Data(message.jsonText().utf8)) as? NSDictionary
        let expected = try JSONSerialization.jsonObject(with: Data(literal.utf8)) as? NSDictionary
        #expect(actual == expected, "\(message.jsonText())", sourceLocation: sourceLocation)
    }

    private let status = StatusPayload(
        robot: RobotStatus(connected: true, battery: 0.5, charging: false, fullyCharged: false, kickstand: .retracted, poleHeight: nil, firmware: "2.1", serial: "D2-1"),
        ipad: IPadStatus(battery: 0.75, charging: true, thermal: .fair),
        session: SessionSummary(driverId: "c1-ab", clients: 2, mediaPeers: 1),
        ts: 1_700_000_000_000
    )

    private let statusJSON = #"""
        {"robot":{"connected":true,"battery":0.5,"charging":false,"fullyCharged":false,"kickstand":"retracted","poleHeight":null,"firmware":"2.1","serial":"D2-1"},
         "ipad":{"battery":0.75,"charging":true,"thermal":"fair"},
         "session":{"driverId":"c1-ab","clients":2,"mediaPeers":1,"congressMode":false,"audioEnabled":true,"requireVideo":false,"driverVideoConnected":false},
         "ts":1700000000000}
        """#

    @Test func welcomeMessage() throws {
        let message = ServerMessage.welcome(.init(
            clientId: "c1-ab", role: .driver, iceServers: [IceServer(url: "stun:stun.example.org:3478")], secure: true,
            limits: DriveLimitsInfo(maxSpeed: 0.6, maxTurn: 0.7), server: ServerInfo(name: "DoubleRobot", version: "0.1.0"),
            status: status
        ))
        try expectJSON(message, equals: """
            {"type":"welcome","v":1,"clientId":"c1-ab","role":"driver","iceServers":[{"urls":["stun:stun.example.org:3478"]}],
             "secure":true,"limits":{"driveHz":20,"driveTimeoutMs":400,"maxSpeed":0.6,"maxTurn":0.7},
             "server":{"name":"DoubleRobot","version":"0.1.0"},"status":\(statusJSON)}
            """)
    }

    @Test func statusMessage() throws {
        var object = try #require(try JSONSerialization.jsonObject(with: Data(statusJSON.utf8)) as? [String: Any])
        object["type"] = "status"
        let literal = String(decoding: try JSONSerialization.data(withJSONObject: object), as: UTF8.self)
        try expectJSON(.status(status), equals: literal)
    }

    @Test func unknownBatteriesAreNull() throws {
        let payload = StatusPayload(robot: .disconnected, ipad: IPadStatus(), session: SessionSummary(), ts: 1)
        try expectJSON(.status(payload), equals: """
            {"type":"status","robot":{"connected":false,"battery":null,"charging":false,"fullyCharged":false,"kickstand":"unknown","poleHeight":null},
             "ipad":{"battery":null,"charging":false,"thermal":"nominal"},"session":{"driverId":null,"clients":0,"mediaPeers":0,"congressMode":false,"audioEnabled":true,"requireVideo":false,"driverVideoConnected":false},"ts":1}
            """)
    }

    @Test func otherServerMessages() throws {
        try expectJSON(.answer(sdp: "v=0\r\n"), equals: #"{"type":"answer","sdp":"v=0\r\n"}"#)
        try expectJSON(.ice(IceCandidate(candidate: "c", sdpMid: "0", sdpMLineIndex: 0)),
                       equals: #"{"type":"ice","candidate":{"candidate":"c","sdpMid":"0","sdpMLineIndex":0}}"#)
        try expectJSON(.ice(nil), equals: #"{"type":"ice","candidate":null}"#)
        try expectJSON(.role(.init(role: .viewer, driverId: "c2", driverName: "Bob", reason: .takeover)),
                       equals: #"{"type":"role","role":"viewer","driverId":"c2","driverName":"Bob","reason":"takeover"}"#)
        try expectJSON(.role(.init(role: .viewer, driverId: nil, reason: .left)),
                       equals: #"{"type":"role","role":"viewer","driverId":null,"reason":"left"}"#)
        try expectJSON(.pong(t: 12345.678), equals: #"{"type":"pong","t":12345.678}"#)
        try expectJSON(.error(code: .mediaUnavailable, message: "no"), equals: #"{"type":"error","code":"media_unavailable","message":"no"}"#)
    }

    @Test func errorCodesMatchSchema() {
        #expect(Set(ErrorCode.allCases.map(\.rawValue)) == [
            "bad_code", "bad_message", "not_driver", "media_full", "media_unavailable", "robot_disconnected",
            "takeover_disabled", "offer_failed", "motion_expired",
        ])
    }

    @Test func iceServerAcceptsStringURLs() throws {
        let server = try JSONDecoder().decode(IceServer.self, from: Data(#"{"urls":"stun:a"}"#.utf8))
        #expect(server.urls == ["stun:a"])
    }

    @Test func pingTimestampRoundTrips() throws {
        let t = 98765.43210000001
        guard case .ping(let decoded) = try ClientMessage.decode(#"{"type":"ping","t":\#(t)}"#) else {
            Issue.record("not a ping")
            return
        }
        let pong = parseJSON(ServerMessage.pong(t: decoded).jsonText())
        #expect(pong["t"] as? Double == t)
    }
}
