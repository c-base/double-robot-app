import Testing
@testable import DoubleKit

@Suite struct DriveSafetyTests {
    let t0 = ContinuousClock.now
    let driver: ClientID = "d"

    private func safety(_ limits: DriveLimits = DriveLimits(acceleration: 1000)) -> DriveSafety {
        var safety = DriveSafety(limits: limits)
        safety.setDriver(driver)
        return safety
    }

    private func ms(_ n: Int) -> ContinuousClock.Instant { t0 + .milliseconds(n) }

    @Test func onlyTheDriverDrives() {
        var s = safety()
        #expect(s.drive(from: "viewer", throttle: 1, turn: 0, now: t0) == .notDriver)
        #expect(s.pole(from: "viewer", action: .up, now: t0) == .notDriver)
        #expect(s.tick(now: ms(50)) == .stopped)
        #expect(s.drive(from: driver, throttle: 1, turn: 0, now: t0) == .accepted)
        #expect(s.tick(now: ms(100)).throttle == 0.6)
    }

    @Test func scalesAndClamps() {
        var s = safety(DriveLimits(maxSpeed: 0.5, maxTurn: 0.25, acceleration: 1000))
        _ = s.drive(from: driver, throttle: 2, turn: -0.5, now: t0)
        let out = s.tick(now: ms(50))
        #expect(out.throttle == 0.5)
        #expect(out.turn == -0.125)

        var limited = safety(DriveLimits(maxSpeed: 7, maxTurn: -1, acceleration: 1000))
        _ = limited.drive(from: driver, throttle: 1, turn: 1, now: t0)
        #expect(limited.tick(now: ms(50)) == RobotOutputs(throttle: 1, turn: 0, pole: .stop))
    }

    @Test func watchdogZeroesAt400ms() {
        var s = safety()
        _ = s.drive(from: driver, throttle: 1, turn: 1, now: t0)
        #expect(s.tick(now: ms(50)).throttle == 0.6)
        #expect(s.tick(now: ms(399)).throttle == 0.6)
        #expect(s.tick(now: ms(400)) == .stopped)
        // Stays zero without fresh input.
        #expect(s.tick(now: ms(450)) == .stopped)
        // Fresh input drives again.
        _ = s.drive(from: driver, throttle: 1, turn: 0, now: ms(460))
        #expect(s.tick(now: ms(500)).throttle == 0.6)
    }

    @Test func refreshedInputKeepsDriving() {
        var s = safety()
        for i in 0..<40 {
            _ = s.drive(from: driver, throttle: 1, turn: 0, now: ms(i * 50))
            #expect(s.tick(now: ms(i * 50 + 25)).throttle == 0.6)
        }
    }

    @Test func slewLimitsAccelerationButNotDeceleration() {
        var s = safety(DriveLimits(maxSpeed: 1, maxTurn: 1, acceleration: 3.0))
        _ = s.drive(from: driver, throttle: 1, turn: 0, now: t0)
        _ = s.tick(now: t0)  // first tick assumes 50 ms
        var out = s.output
        #expect(abs(out.throttle - 0.15) < 1e-9)
        for i in 1...3 {
            _ = s.drive(from: driver, throttle: 1, turn: 0, now: ms(i * 50))
            out = s.tick(now: ms(i * 50))
        }
        #expect(abs(out.throttle - 0.6) < 1e-9)  // 3.0/s × 200 ms
        // Releasing drops to zero at once.
        _ = s.drive(from: driver, throttle: 0, turn: 0, now: ms(200))
        #expect(s.tick(now: ms(250)).throttle == 0)
        // Reducing magnitude is immediate too.
        _ = s.drive(from: driver, throttle: -1, turn: 0, now: ms(300))
        for i in 0..<10 { out = s.tick(now: ms(300 + i * 50)); _ = s.drive(from: driver, throttle: -1, turn: 0, now: ms(300 + i * 50)) }
        #expect(out.throttle == -1)
        _ = s.drive(from: driver, throttle: -0.2, turn: 0, now: ms(800))
        #expect(s.tick(now: ms(850)).throttle == -0.2)
        // Reversing passes through zero, then ramps.
        _ = s.drive(from: driver, throttle: 1, turn: 0, now: ms(860))
        #expect(abs(s.tick(now: ms(900)).throttle - 0.15) < 1e-9)  // 3.0 × 50 ms since the last tick
    }

    @Test func slewHelper() {
        #expect(DriveSafety.slew(from: 0, to: 1, step: 0.1) == 0.1)
        #expect(DriveSafety.slew(from: 0.5, to: 0.2, step: 0.1) == 0.2)
        #expect(DriveSafety.slew(from: 0.5, to: -1, step: 0.1) == -0.1)
        #expect(DriveSafety.slew(from: -0.5, to: 0, step: 0.1) == 0)
    }

    @Test func poleTimesOutAfter600ms() {
        var s = safety()
        #expect(s.pole(from: driver, action: .up, now: t0) == .accepted)
        #expect(s.tick(now: ms(50)).pole == .up)
        _ = s.pole(from: driver, action: .up, now: ms(200))
        #expect(s.tick(now: ms(799)).pole == .up)
        #expect(s.tick(now: ms(800)).pole == .stop)
        _ = s.pole(from: driver, action: .down, now: ms(900))
        #expect(s.tick(now: ms(950)).pole == .down)
        _ = s.pole(from: driver, action: .stop, now: ms(960))
        #expect(s.tick(now: ms(1000)).pole == .stop)
    }

    @Test func driverChangeAndAllStopStopEverything() {
        var s = safety()
        _ = s.drive(from: driver, throttle: 1, turn: 1, now: t0)
        _ = s.pole(from: driver, action: .up, now: t0)
        #expect(!s.tick(now: ms(50)).isStopped)
        s.setDriver("other")
        #expect(s.output == .stopped)
        #expect(s.tick(now: ms(100)) == .stopped)
        // The old target doesn't come back for the new driver.
        #expect(s.drive(from: driver, throttle: 1, turn: 0, now: ms(110)) == .notDriver)

        _ = s.drive(from: "other", throttle: 1, turn: 0, now: ms(120))
        _ = s.tick(now: ms(150))
        s.allStop()
        #expect(s.output == .stopped)
        #expect(s.tick(now: ms(200)) == .stopped)
    }

    @Test func requireVideoGatesDriving() {
        var s = DriveSafety(limits: DriveLimits(acceleration: 1000, requireVideo: true))
        s.setDriver(driver, mediaState: nil)
        #expect(s.drive(from: driver, throttle: 1, turn: 0, now: t0) == .videoRequired)
        #expect(s.tick(now: ms(50)) == .stopped)

        s.updateMedia(.connected, for: driver)
        #expect(s.drive(from: driver, throttle: 1, turn: 0, now: ms(60)) == .accepted)
        #expect(s.tick(now: ms(100)).throttle == 0.6)

        // Another client's video doesn't matter.
        s.updateMedia(.failed, for: "viewer")
        #expect(s.tick(now: ms(150)).throttle == 0.6)

        // Video drops: stop at once, and ignore drive until it's back.
        s.updateMedia(.disconnected, for: driver)
        #expect(s.output == .stopped)
        #expect(s.drive(from: driver, throttle: 1, turn: 0, now: ms(160)) == .videoRequired)
        #expect(s.tick(now: ms(200)) == .stopped)

        s.updateMedia(.connected, for: driver)
        #expect(s.tick(now: ms(250)) == .stopped)  // needs fresh input
    }

    @Test func eStopLatchesUntilNeutralDrive() {
        var s = safety()
        _ = s.drive(from: driver, throttle: 1, turn: 0, now: t0)
        _ = s.pole(from: driver, action: .up, now: t0)
        #expect(!s.tick(now: ms(50)).isStopped)

        s.eStop()
        #expect(s.output == .stopped)
        #expect(s.eStopped)
        // The driver's browser hasn't seen the stop yet and keeps sending the held key.
        #expect(s.drive(from: driver, throttle: 1, turn: 0, now: ms(60)) == .eStopped)
        #expect(s.pole(from: driver, action: .up, now: ms(60)) == .eStopped)
        #expect(s.tick(now: ms(100)) == .stopped)
        #expect(s.drive(from: driver, throttle: 0.2, turn: -0.1, now: ms(110)) == .eStopped)
        #expect(s.tick(now: ms(150)) == .stopped)
        // Pole stop still goes through.
        #expect(s.pole(from: driver, action: .stop, now: ms(160)) == .accepted)

        // Released: a neutral drive re-arms, and the next press drives.
        #expect(s.drive(from: driver, throttle: 0, turn: 0, now: ms(200)) == .accepted)
        #expect(!s.eStopped)
        #expect(s.tick(now: ms(250)) == .stopped)
        #expect(s.drive(from: driver, throttle: 1, turn: 0, now: ms(260)) == .accepted)
        #expect(s.tick(now: ms(300)).throttle == 0.6)
        #expect(s.pole(from: driver, action: .up, now: ms(300)) == .accepted)
    }

    @Test func eStopLatchIsClearedByDriverChangeOnly() {
        var s = safety()
        s.eStop()
        s.setDriver(driver)  // same driver: still latched
        #expect(s.drive(from: driver, throttle: 1, turn: 0, now: t0) == .eStopped)
        s.setDriver("other")
        #expect(!s.eStopped)
        #expect(s.drive(from: "other", throttle: 1, turn: 0, now: t0) == .accepted)
        // allStop alone (driver handoff, robot disconnect) doesn't latch.
        s.allStop()
        #expect(s.drive(from: "other", throttle: 1, turn: 0, now: ms(10)) == .accepted)
    }

    @Test func videoLossStopsAndGatesThePole() {
        var s = DriveSafety(limits: DriveLimits(acceleration: 1000, requireVideo: true))
        s.setDriver(driver, mediaState: .connected)
        #expect(s.pole(from: driver, action: .up, now: t0) == .accepted)
        #expect(s.tick(now: ms(50)).pole == .up)

        s.updateMedia(.disconnected, for: driver)
        #expect(s.output.pole == .stop)
        #expect(s.tick(now: ms(100)).pole == .stop)
        // Refreshing the held pole button without video doesn't move it again.
        #expect(s.pole(from: driver, action: .up, now: ms(200)) == .videoRequired)
        #expect(s.tick(now: ms(250)).pole == .stop)
        #expect(s.pole(from: driver, action: .stop, now: ms(260)) == .accepted)

        // Turning requireVideo on while the pole moves without video stops it too.
        var t = DriveSafety(limits: DriveLimits(acceleration: 1000))
        t.setDriver(driver, mediaState: nil)
        _ = t.pole(from: driver, action: .down, now: t0)
        #expect(t.tick(now: ms(50)).pole == .down)
        t.limits.requireVideo = true
        #expect(t.tick(now: ms(100)).pole == .stop)
    }

    @Test func localPadIsExemptFromVideo() {
        var s = DriveSafety(limits: DriveLimits(acceleration: 1000, requireVideo: true))
        s.setDriver(.localPad, videoExempt: true)
        #expect(s.drive(from: .localPad, throttle: 1, turn: 0, now: t0) == .accepted)
        #expect(s.tick(now: ms(50)).throttle == 0.6)
    }
}
