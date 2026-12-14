import Testing
@testable import DoubleRobot

/// A started, manually clocked robot.
private func startedRobot() async -> SimulatedRobot {
    let robot = SimulatedRobot(realtime: false)
    await robot.start()
    return robot
}

/// A started robot standing on its wheels (kickstand retracted).
private func standingRobot() async -> SimulatedRobot {
    let robot = await startedRobot()
    await robot.retractKickstand()
    await robot.advance(by: SimulatedRobot.kickstandTransition)
    return robot
}

/// Drives for `duration`, feeding the watchdog every 100 ms like `DriveLoop` would.
private func hold(_ robot: SimulatedRobot, throttle: Double, turn: Double, for duration: Duration) async {
    var left = duration
    while left > .zero {
        await robot.drive(throttle: throttle, turn: turn)
        let step = min(left, .milliseconds(100))
        await robot.advance(by: step)
        left -= step
    }
}

@Suite struct SimulatedRobotTests {
    @Test func statusStreamYieldsCurrentValueFirst() async {
        let robot = SimulatedRobot(realtime: false)
        var updates = await robot.statusUpdates().makeAsyncIterator()
        let first = await updates.next()
        #expect(first?.connected == false)

        await robot.start()
        let second = await updates.next()
        #expect(second?.connected == true)
    }

    @Test func identity() async {
        let status = await SimulatedRobot(realtime: false).status
        #expect(status.firmware == "sim")
        #expect(status.serial == "SIM-0001")
        #expect(status.kickstand == .deployed)
        #expect(status.battery == 0.8)
        #expect(status.poleHeight == 0)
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

    @Test func kickstandTransitionsTakeOneAndAHalfSeconds() async {
        let robot = await startedRobot()
        await robot.retractKickstand()
        #expect(await robot.status.kickstand == .retracting)
        await robot.advance(by: .milliseconds(1450))
        #expect(await robot.status.kickstand == .retracting)
        await robot.advance(by: .milliseconds(50))
        #expect(await robot.status.kickstand == .retracted)

        await robot.deployKickstand()
        #expect(await robot.status.kickstand == .deploying)
        await robot.advance(by: .milliseconds(1500))
        #expect(await robot.status.kickstand == .deployed)
    }

    @Test func repeatedKickstandCommandsDoNotRestartTheTransition() async {
        let robot = await startedRobot()
        await robot.retractKickstand()
        await robot.advance(by: .milliseconds(1000))
        await robot.retractKickstand()
        await robot.advance(by: .milliseconds(500))
        #expect(await robot.status.kickstand == .retracted)
        await robot.retractKickstand()
        #expect(await robot.status.kickstand == .retracted)
    }

    @Test func reversingMidTransition() async {
        let robot = await startedRobot()
        await robot.retractKickstand()
        await robot.advance(by: .milliseconds(700))
        await robot.deployKickstand()
        #expect(await robot.status.kickstand == .deploying)
        await robot.advance(by: .milliseconds(1500))
        #expect(await robot.status.kickstand == .deployed)
    }

    @Test func ignoresDriveWhileParkedButRecordsTarget() async {
        let robot = await startedRobot()
        await hold(robot, throttle: 1, turn: 0.5, for: .seconds(1))
        #expect(await robot.pose == SimulatedRobot.Pose())
        #expect(await robot.driveTarget == (1, 0.5))
    }

    @Test func drivesForwardWhenStanding() async {
        let robot = await standingRobot()
        await hold(robot, throttle: 1, turn: 0, for: .seconds(2))
        let pose = await robot.pose
        #expect(abs(pose.x - 2 * SimulatedRobot.maxSpeed) < 1e-9)
        #expect(abs(pose.y) < 1e-9)
        #expect(pose.heading == 0)
    }

    @Test func positiveTurnIsClockwise() async {
        let robot = await standingRobot()
        await hold(robot, throttle: 0, turn: 1, for: .milliseconds(500))
        let pose = await robot.pose
        #expect(abs(pose.heading + SimulatedRobot.maxTurnRate / 2) < 1e-9)
        // Driving forward after turning right moves towards -y.
        await hold(robot, throttle: 1, turn: 0, for: .seconds(1))
        #expect(await robot.pose.y < 0)
    }

    @Test func headingStaysInRange() async {
        let robot = await standingRobot()
        await hold(robot, throttle: 0, turn: -1, for: .seconds(5))   // 450° counter-clockwise
        let heading = await robot.pose.heading
        #expect(heading <= .pi && heading >= -.pi)
        #expect(abs(heading - .pi / 2) < 1e-6)
    }

    @Test func watchdogStopsAfter500ms() async {
        let robot = await standingRobot()
        await robot.drive(throttle: 1, turn: 0)
        await robot.advance(by: .milliseconds(450))
        #expect(await robot.driveTarget == (1, 0))
        await robot.advance(by: .milliseconds(50))
        #expect(await robot.driveTarget == (0, 0))
        let x = await robot.pose.x
        await robot.advance(by: .seconds(1))
        #expect(await robot.pose.x == x)
    }

    @Test func poleMovesAtRateAndStopsAtTheTop() async {
        let robot = await startedRobot()
        await robot.pole(.up)
        await robot.advance(by: .milliseconds(2500))
        #expect(await robot.status.poleHeight == 0.5)
        await robot.advance(by: .seconds(5))
        #expect(await robot.status.poleHeight == 1)
        #expect(await robot.poleAction == .stop)

        await robot.pole(.down)
        await robot.advance(by: .seconds(1))
        #expect(await robot.status.poleHeight == 0.8)
        await robot.pole(.stop)
        await robot.advance(by: .seconds(1))
        #expect(await robot.status.poleHeight == 0.8)
        await robot.pole(.down)
        await robot.advance(by: .seconds(10))
        #expect(await robot.status.poleHeight == 0)
        #expect(await robot.poleAction == .stop)
    }

    @Test func throttleHalvedWithPoleUp() async {
        let robot = await standingRobot()
        await robot.pole(.up)
        await robot.advance(by: .seconds(5))
        await hold(robot, throttle: 1, turn: 0, for: .seconds(1))
        #expect(abs(await robot.pose.x - SimulatedRobot.maxSpeed / 2) < 1e-9)
    }

    @Test func batteryDrainsSlowly() async {
        let robot = await startedRobot()
        await robot.advance(by: .seconds(100))
        #expect(await robot.status.battery == 0.79)
        await robot.advance(by: .seconds(100_000))
        #expect(await robot.status.battery == 0.05)
    }

    @Test func nothingMovesBeforeStart() async {
        let robot = SimulatedRobot(realtime: false)
        await robot.pole(.up)
        await robot.advance(by: .seconds(2))
        #expect(await robot.status.poleHeight == 0)
        #expect(await robot.status.battery == 0.8)
    }

    @Test func shutdownStopsAndDisconnects() async {
        let robot = await standingRobot()
        await robot.drive(throttle: 1, turn: 0)
        await robot.pole(.up)
        await robot.shutdown()
        #expect(await robot.status.connected == false)
        #expect(await robot.driveTarget == (0, 0))
        #expect(await robot.poleAction == .stop)
    }

    @Test func publishesDiscreteChangesAtOnceAndContinuousOnesAt2Hz() async {
        let robot = await startedRobot()
        let stream = await robot.statusUpdates()
        var updates = stream.makeAsyncIterator()
        #expect(await updates.next()?.connected == true)

        await robot.retractKickstand()
        #expect(await updates.next()?.kickstand == .retracting)

        // The pole moves 1 % every 50 ms; with a 2 Hz limit that is one update per 10 %.
        await robot.pole(.up)
        await robot.advance(by: .milliseconds(500))
        #expect(await updates.next()?.poleHeight == 0.1)
        await robot.advance(by: .milliseconds(500))
        #expect(await updates.next()?.poleHeight == 0.2)
    }

    @Test func requestStatusPublishes() async {
        let robot = await startedRobot()
        var updates = await robot.statusUpdates().makeAsyncIterator()
        _ = await updates.next()
        await robot.requestStatus()
        #expect(await updates.next()?.connected == true)
    }

    @Test func streamsFinishWhenRobotIsReleased() async {
        var robot: SimulatedRobot? = SimulatedRobot(realtime: false)
        let stream = await robot!.statusUpdates()
        robot = nil
        var count = 0
        for await _ in stream { count += 1 }
        #expect(count == 1)
    }

    @Test func realtimeLoopAdvancesTime() async throws {
        let robot = SimulatedRobot()
        await robot.start()
        try await Task.sleep(for: .milliseconds(300))
        #expect(await robot.elapsed >= .milliseconds(100))
        await robot.shutdown()
        let stopped = await robot.elapsed
        try await Task.sleep(for: .milliseconds(150))
        #expect(await robot.elapsed == stopped)
    }
}
