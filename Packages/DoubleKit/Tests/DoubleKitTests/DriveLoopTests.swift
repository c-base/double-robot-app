import Testing
@testable import DoubleKit

/// Records pole and stop calls; can hold the next `drive` call until released, like a robot whose
/// calls hop to another executor and take a moment.
actor GateRobot: RobotController {
    var status = RobotStatus(connected: true)
    private(set) var log: [String] = []
    private var holdNext = false
    private var held: CheckedContinuation<Void, Never>?

    func start() {}
    func shutdown() {}
    func drive(throttle: Double, turn: Double) async {
        guard holdNext else { return }
        holdNext = false
        await withCheckedContinuation { held = $0 }
    }
    func pole(_ action: PoleAction) { log.append("pole \(action)") }
    func deployKickstand() {}
    func retractKickstand() {}
    func stop() { log.append("stop") }
    func requestStatus() {}
    func setHeadPower(_ on: Bool) {}
    func statusUpdates() -> AsyncStream<RobotStatus> { AsyncStream { $0.yield(RobotStatus(connected: true)) } }

    func holdNextDrive() { holdNext = true }
    var isHolding: Bool { held != nil }
    func release() {
        held?.resume()
        held = nil
    }
}

@Suite(.timeLimit(.minutes(1))) struct DriveLoopTests {
    let driver: ClientID = "d"

    /// A pole stop handled while a tick is suspended in `robot.drive` must not be followed by that
    /// tick's stale pole up.
    @Test func poleStopDuringTickIsTheLastWord() async throws {
        let robot = GateRobot()
        let loop = DriveLoop(robot: robot, limits: DriveLimits(acceleration: 1000), interval: .milliseconds(20))
        await loop.setDriver(driver)
        #expect(await loop.pole(from: driver, action: .up) == .accepted)
        await robot.holdNextDrive()
        await loop.start()
        try await eventually { await robot.isHolding }   // the tick computed pole up, then suspended

        #expect(await loop.pole(from: driver, action: .stop) == .accepted)
        let afterStop = await robot.log.count
        #expect(await robot.log.last == "pole stop")
        await robot.release()
        try await Task.sleep(for: .milliseconds(100))
        let log = await robot.log
        #expect(!log.dropFirst(afterStop).contains("pole up"), "\(log)")
        await loop.stop()
    }

    /// With `requireVideo`, losing video stops the pole and the loop doesn't send it up again.
    @Test func videoLossStopsThePoleForGood() async throws {
        let robot = FakeRobot()
        let loop = DriveLoop(robot: robot, limits: DriveLimits(requireVideo: true), interval: .milliseconds(20))
        await loop.setDriver(driver, mediaState: .connected)
        await loop.start()
        #expect(await loop.pole(from: driver, action: .up) == .accepted)
        try await eventually { await robot.poleActions == [.up] }

        let stops = await robot.stopCount
        await loop.updateMedia(.disconnected, for: driver)
        #expect(await robot.stopCount > stops)
        // The browser keeps refreshing the held button.
        #expect(await loop.pole(from: driver, action: .up) == .videoRequired)
        try await Task.sleep(for: .milliseconds(150))
        let actions = await robot.poleActions
        #expect(actions.filter { $0 == .up }.count == 1, "\(actions)")
        #expect(await loop.outputs.pole == .stop)
        await loop.stop()
    }

    @Test func eStopLatchesUntilNeutralDrive() async throws {
        let robot = FakeRobot()
        let loop = DriveLoop(robot: robot, limits: DriveLimits(acceleration: 1000), interval: .milliseconds(20))
        await loop.setDriver(driver)
        await loop.start()
        #expect(await loop.drive(from: driver, throttle: 1, turn: 0) == .accepted)
        try await eventually { await robot.lastDrive.throttle == 0.6 }

        await loop.eStop()
        #expect(await loop.eStopped)
        #expect(await loop.drive(from: driver, throttle: 1, turn: 0) == .eStopped)
        try await Task.sleep(for: .milliseconds(100))
        #expect(await robot.lastDrive == (0, 0))

        #expect(await loop.drive(from: driver, throttle: 0, turn: 0) == .accepted)
        #expect(await loop.drive(from: driver, throttle: 1, turn: 0) == .accepted)
        try await eventually { await robot.lastDrive.throttle == 0.6 }
        await loop.stop()
    }
}
