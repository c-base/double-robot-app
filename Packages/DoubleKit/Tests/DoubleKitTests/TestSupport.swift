import Foundation
import os
@testable import DoubleKit

/// A robot that records what it was told.
actor FakeRobot: RobotController {
    var status: RobotStatus
    private(set) var lastDrive: (throttle: Double, turn: Double) = (0, 0)
    private(set) var driveCount = 0
    private(set) var stopCount = 0
    private(set) var poleActions: [PoleAction] = []
    private(set) var kickstandCalls: [KickstandAction] = []
    private var subscribers: [Int: AsyncStream<RobotStatus>.Continuation] = [:]
    private var nextID = 0

    init(connected: Bool = true) {
        status = RobotStatus(connected: connected, battery: 0.5, kickstand: .retracted, poleHeight: 0.2)
    }

    func start() {}
    func shutdown() async { await stop() }

    func drive(throttle: Double, turn: Double) {
        lastDrive = (throttle, turn)
        driveCount += 1
    }

    func pole(_ action: PoleAction) { poleActions.append(action) }
    func deployKickstand() { kickstandCalls.append(.deploy) }
    func retractKickstand() { kickstandCalls.append(.retract) }

    private var stopGate: AsyncStream<Void>?

    func pauseNextStop() -> AsyncStream<Void>.Continuation {
        let (stream, gate) = AsyncStream.makeStream(of: Void.self)
        stopGate = stream
        return gate
    }

    func stop() async {
        stopCount += 1
        lastDrive = (0, 0)
        if let gate = stopGate {
            stopGate = nil
            for await _ in gate {}
        }
    }

    func requestStatus() { setStatus(status) }
    func setHeadPower(_ on: Bool) {}

    func setStatus(_ status: RobotStatus) {
        self.status = status
        for continuation in subscribers.values { continuation.yield(status) }
    }

    func statusUpdates() -> AsyncStream<RobotStatus> {
        let (stream, continuation) = AsyncStream.makeStream(of: RobotStatus.self, bufferingPolicy: .bufferingNewest(8))
        let id = nextID
        nextID += 1
        subscribers[id] = continuation
        continuation.yield(status)
        return stream
    }
}

/// An in-memory client connection.
final class FakeTransport: ClientTransport, @unchecked Sendable {
    private struct State {
        var sent: [String] = []
        var closed: (code: UInt16, reason: String)?
    }

    let inbound: AsyncStream<String>
    let remoteAddress: String?
    private let inboundSink: AsyncStream<String>.Continuation
    private let state = OSAllocatedUnfairLock(initialState: State())

    init(remoteAddress: String? = "10.0.0.9") {
        self.remoteAddress = remoteAddress
        (inbound, inboundSink) = AsyncStream.makeStream(of: String.self)
    }

    func send(_ text: String) -> Bool {
        state.withLock { state in
            guard state.closed == nil else { return false }
            state.sent.append(text)
            return true
        }
    }

    func close(code: UInt16, reason: String) {
        state.withLock { state in
            if state.closed == nil { state.closed = (code, reason) }
        }
        inboundSink.finish()
    }

    /// Simulates a message from the browser.
    func receive(_ json: String) { inboundSink.yield(json) }

    /// Simulates the socket dropping.
    func drop() { inboundSink.finish() }

    var sent: [String] { state.withLock { $0.sent } }
    var closeCode: UInt16? { state.withLock { $0.closed?.code } }
}

typealias JSONObject = [String: Any]

func parseJSON(_ text: String) -> JSONObject {
    (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? JSONObject ?? [:]
}

struct TimeoutError: Error, CustomStringConvertible {
    var description: String
}

/// Polls `condition` every 5 ms until it's true or `timeout` passes.
func eventually(
    timeout: Duration = .seconds(3), _ what: String = "condition",
    _ condition: @Sendable () async -> Bool
) async throws {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
        if await condition() { return }
        try await Task.sleep(for: .milliseconds(5))
    }
    throw TimeoutError(description: "timed out waiting for \(what)")
}

/// Reads one fake client's outbound messages in order.
final class ClientReader: @unchecked Sendable {
    let transport: FakeTransport
    private var cursor = 0

    init(_ transport: FakeTransport) { self.transport = transport }

    /// The next message of `type` after the cursor, skipping others (e.g. periodic `status`).
    func next(_ type: String, timeout: Duration = .seconds(3)) async throws -> JSONObject {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            let sent = transport.sent
            while cursor < sent.count {
                let message = parseJSON(sent[cursor])
                cursor += 1
                if message["type"] as? String == type { return message }
            }
            try await Task.sleep(for: .milliseconds(5))
        }
        throw TimeoutError(description: "no \(type) message; got \(transport.sent.suffix(5))")
    }

    /// Messages of `type` after the cursor (doesn't move the cursor).
    func pending(_ type: String) -> [JSONObject] {
        transport.sent.dropFirst(cursor).map(parseJSON).filter { $0["type"] as? String == type }
    }

    /// Every message of `type` ever sent, ignoring the cursor.
    func all(_ type: String) -> [JSONObject] {
        transport.sent.map(parseJSON).filter { $0["type"] as? String == type }
    }
}

/// A media engine that answers every offer with a fixed SDP and records calls.
final class FakeMedia: MediaSignaling, @unchecked Sendable {
    struct Calls {
        var offers: [ClientID] = []
        var cameraOffers: [String] = []
        var candidates: [(ClientID, IceCandidate?)] = []
        var left: [ClientID] = []
        var drivers: [ClientID?] = []
        /// offer start/end and candidates, in the order the engine saw them.
        var order: [String] = []
    }

    let events: AsyncStream<MediaEvent>
    private let sink: AsyncStream<MediaEvent>.Continuation
    private let state = OSAllocatedUnfairLock(initialState: Calls())
    private let failure = OSAllocatedUnfairLock<MediaError?>(initialState: nil)
    private let offerDelay = OSAllocatedUnfairLock<Duration>(initialState: .zero)

    private let onLeave: @Sendable () async -> Void

    init(onLeave: @escaping @Sendable () async -> Void = {}) {
        self.onLeave = onLeave
        (events, sink) = AsyncStream.makeStream(of: MediaEvent.self)
    }

    var calls: Calls { state.withLock { $0 } }

    func failNextOffers(with error: MediaError?) { failure.withLock { $0 = error } }

    /// Makes `handleOffer` take this long, like an engine busy on the main actor.
    func setOfferDelay(_ delay: Duration) { offerDelay.withLock { $0 = delay } }

    func emit(_ event: MediaEvent) { sink.yield(event) }

    func handleOffer(client: ClientID, sdp: String, shareCamera: Bool) async throws -> String {
        if shareCamera { state.withLock { $0.cameraOffers.append(sdp) } }
        return try await handleOffer(client: client, sdp: sdp)
    }

    func handleOffer(client: ClientID, sdp: String) async throws -> String {
        state.withLock {
            $0.offers.append(client)
            $0.order.append("offer \(sdp)")
        }
        let delay = offerDelay.withLock { $0 }
        if delay > .zero { try? await Task.sleep(for: delay) }
        state.withLock { $0.order.append("answered \(sdp)") }
        if let error = failure.withLock({ $0 }) { throw error }
        sink.yield(.localCandidate(client, IceCandidate(candidate: "candidate:1 1 udp 1 10.0.0.1 5000 typ host", sdpMid: "0", sdpMLineIndex: 0)))
        return "answer-for-\(sdp)"
    }

    func handleRemoteCandidate(client: ClientID, candidate: IceCandidate?) async {
        state.withLock {
            $0.candidates.append((client, candidate))
            $0.order.append("ice")
        }
    }

    func clientDidLeave(_ client: ClientID) async {
        state.withLock { $0.left.append(client) }
        await onLeave()
    }

    func driverDidChange(_ driver: ClientID?) async {
        state.withLock { $0.drivers.append(driver) }
    }
}

func joinJSON(key: String, code: String? = nil, wantControl: Bool = true, name: String? = nil) -> String {
    var object: JSONObject = ["type": "join", "v": 1, "clientKey": key, "wantControl": wantControl]
    if let code { object["code"] = code }
    if let name { object["name"] = name }
    let data = try! JSONSerialization.data(withJSONObject: object)
    return String(decoding: data, as: UTF8.self)
}

func driveJSON(_ throttle: Double, _ turn: Double) -> String {
    #"{"type":"drive","throttle":\#(throttle),"turn":\#(turn)}"#
}

extension HubTimings {
    /// Fast timings for tests: instant acceleration, short liveness.
    static let fast = HubTimings(
        livenessTimeout: .seconds(5), statusInterval: .milliseconds(100), reclaimGrace: .seconds(15),
        acceleration: 1000
    )
}
