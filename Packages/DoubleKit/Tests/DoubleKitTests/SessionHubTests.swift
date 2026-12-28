import Foundation
import os
import Testing
@testable import DoubleKit

@Suite(.timeLimit(.minutes(1))) struct SessionHubTests {
    let robot = FakeRobot()

    private func makeHub(
        media: FakeMedia? = nil, config: HubConfig = HubConfig(requireCode: false),
        timings: HubTimings = .fast
    ) async -> SessionHub {
        let hub = SessionHub(robot: robot, media: media, config: config, timings: timings) {
            IPadStatus(battery: 0.9, charging: true, thermal: .nominal)
        }
        await hub.start()
        return hub
    }

    /// Connects a fake client and serves it in the background.
    private func connect(_ hub: SessionHub, secure: Bool = true) -> (FakeTransport, ClientReader) {
        let transport = FakeTransport()
        Task { await hub.serve(transport, secure: secure) }
        return (transport, ClientReader(transport))
    }

    private func joined(
        _ hub: SessionHub, key: String, wantControl: Bool = true, name: String? = nil, secure: Bool = true
    ) async throws -> (FakeTransport, ClientReader, JSONObject) {
        let (transport, reader) = connect(hub, secure: secure)
        transport.receive(joinJSON(key: key, wantControl: wantControl, name: name))
        let welcome = try await reader.next("welcome")
        return (transport, reader, welcome)
    }

    @Test func joinGetsWelcome() async throws {
        let hub = await makeHub()
        let (_, _, welcome) = try await joined(hub, key: "k1", name: "Ann", secure: true)
        #expect(welcome["v"] as? Int == 1)
        #expect(welcome["role"] as? String == "driver")
        #expect(welcome["secure"] as? Bool == true)
        let limits = try #require(welcome["limits"] as? JSONObject)
        #expect(limits["driveHz"] as? Int == 20)
        #expect(limits["driveTimeoutMs"] as? Int == 400)
        #expect(limits["maxSpeed"] as? Double == 0.6)
        let status = try #require(welcome["status"] as? JSONObject)
        let session = try #require(status["session"] as? JSONObject)
        #expect(session["driverId"] as? String == welcome["clientId"] as? String)
        #expect(session["clients"] as? Int == 1)
        let ipad = try #require(status["ipad"] as? JSONObject)
        #expect(ipad["battery"] as? Double == 0.9)

        let (_, _, second) = try await joined(hub, key: "k2", secure: false)
        #expect(second["role"] as? String == "viewer")
        #expect(second["secure"] as? Bool == false)
        await hub.stop()
    }

    @Test func globalCodeLockoutIsLogged() async throws {
        let hub = await makeHub(config: HubConfig(requireCode: true, accessCode: "4321"))
        let logged = OSAllocatedUnfairLock(initialState: false)
        let watcher = Task {
            for await event in hub.events {
                if case .error(let text) = event, text.contains("wrong access codes") { logged.withLock { $0 = true } }
            }
        }
        defer { watcher.cancel() }
        for i in 0...20 {
            let transport = FakeTransport(remoteAddress: "10.0.9.\(i)")
            Task { await hub.serve(transport, secure: true) }
            transport.receive(joinJSON(key: "k\(i)", code: "0000"))
            try await eventually { transport.closeCode == HubCloseCode.badCode }
        }
        try await eventually("lockout logged") { logged.withLock { $0 } }
        // Switching modes must not let clients bypass the lockout.
        await hub.updateConfig(HubConfig(requireCode: true, accessCode: "4321", congressMode: true))
        let late = FakeTransport(remoteAddress: "10.0.10.1")
        Task { await hub.serve(late, secure: true) }
        late.receive(joinJSON(key: "late", code: "4321"))
        try await eventually { late.closeCode == HubCloseCode.badCode }
        await hub.stop()
    }

    @Test func wrongCodeIsRejectedAndClosed() async throws {
        let hub = await makeHub(config: HubConfig(requireCode: true, accessCode: "4321"))
        let (transport, reader) = connect(hub)
        transport.receive(joinJSON(key: "k", code: "0000"))
        let error = try await reader.next("error")
        #expect(error["code"] as? String == "bad_code")
        try await eventually { transport.closeCode == HubCloseCode.badCode }
        #expect(reader.pending("welcome").isEmpty)

        let (ok, okReader) = connect(hub)
        ok.receive(joinJSON(key: "k2", code: "4321"))
        _ = try await okReader.next("welcome")
        await hub.stop()
    }

    @Test func firstMessageMustBeJoin() async throws {
        let hub = await makeHub()
        let (transport, reader) = connect(hub)
        transport.receive(#"{"type":"ping","t":1}"#)
        #expect(try await reader.next("error")["code"] as? String == "bad_message")
        try await eventually { transport.closeCode == HubCloseCode.badMessage }

        let (garbage, garbageReader) = connect(hub)
        garbage.receive("{nope")
        #expect(try await garbageReader.next("error")["code"] as? String == "bad_message")
        try await eventually { garbage.closeCode == HubCloseCode.badMessage }
        await hub.stop()
    }

    @Test func pingPongAndBadMessageAfterJoin() async throws {
        let hub = await makeHub()
        let (transport, reader, _) = try await joined(hub, key: "k")
        transport.receive(#"{"type":"ping","t":1234.5}"#)
        #expect(try await reader.next("pong")["t"] as? Double == 1234.5)
        transport.receive(#"{"type":"warp"}"#)
        #expect(try await reader.next("error")["code"] as? String == "bad_message")
        #expect(transport.closeCode == nil)  // joined clients stay connected
        await hub.stop()
    }

    @Test func driverDrivesScaledAndDisconnectStops() async throws {
        let hub = await makeHub()
        let (driver, _, _) = try await joined(hub, key: "d")
        let (_, viewerReader, _) = try await joined(hub, key: "v", wantControl: false)

        driver.receive(driveJSON(1, -1))
        try await eventually("scaled drive") {
            let drive = await robot.lastDrive
            return drive.throttle == 0.6 && drive.turn == -0.7
        }

        let stopsBefore = await robot.stopCount
        driver.drop()
        try await eventually("robot stopped") { await robot.stopCount > stopsBefore }
        #expect(await robot.lastDrive == (0, 0))
        let role = try await viewerReader.next("role")
        #expect(role["reason"] as? String == "left")
        #expect(role["driverId"] is NSNull)
        #expect(role["role"] as? String == "viewer")
        #expect(await hub.driverID == nil)
        await hub.stop()
    }

    @Test func watchdogStopsWhenDriveStops() async throws {
        let hub = await makeHub()
        let (driver, _, _) = try await joined(hub, key: "d")
        driver.receive(driveJSON(1, 0))
        try await eventually { await robot.lastDrive.throttle == 0.6 }
        // No more drive messages: the 400 ms watchdog zeroes the output.
        try await eventually(timeout: .seconds(2), "watchdog") { await robot.lastDrive.throttle == 0 }
        await hub.stop()
    }

    @Test func delayedRefreshCannotRestartMotionAfterWatchdogStop() async throws {
        let hub = await makeHub()
        let (driver, reader, _) = try await joined(hub, key: "d")
        let rotate = #"{"type":"drive","throttle":0,"turn":-1,"refreshOnly":true,"motionId":41}"#
        let raise = #"{"type":"pole","action":"up","refreshOnly":true,"motionId":42}"#
        driver.receive(driveJSON(0, -1))
        driver.receive(#"{"type":"pole","action":"up"}"#)
        try await eventually { await robot.lastDrive.turn < 0 }
        try await eventually { await robot.poleActions.last == .up }
        // Timely repeats keep both motions active beyond their original deadlines.
        for _ in 0..<7 {
            try await Task.sleep(for: .milliseconds(100))
            driver.receive(rotate)
            driver.receive(raise)
        }
        #expect(await robot.lastDrive.turn < 0)
        #expect(await robot.poleActions.last == .up)
        try await eventually { await robot.lastDrive.turn == 0 }
        try await eventually { await robot.poleActions.last == .stop }

        driver.receive(rotate)
        driver.receive(raise)
        for id in [41, 42] {
            let error = try await reader.next("error")
            #expect(error["code"] as? String == "motion_expired")
            #expect(error["motionId"] as? Int == id)
        }
        try await Task.sleep(for: .milliseconds(100))
        #expect(await robot.lastDrive.turn == 0)
        #expect(await robot.poleActions.last == .stop)
        driver.receive(driveJSON(0, 1))
        try await eventually { await robot.lastDrive.turn > 0 }
        await hub.stop()
    }

    @Test func viewerCannotDrive() async throws {
        let hub = await makeHub()
        _ = try await joined(hub, key: "d")
        let (viewer, reader, _) = try await joined(hub, key: "v", wantControl: false)
        viewer.receive(driveJSON(1, 0))
        viewer.receive(driveJSON(1, 0))
        #expect(try await reader.next("error")["code"] as? String == "not_driver")
        try await Task.sleep(for: .milliseconds(100))
        #expect(reader.pending("error").isEmpty)  // rate-limited
        #expect(await robot.lastDrive == (0, 0))
        await hub.stop()
    }

    @Test func anyoneCanStop() async throws {
        let hub = await makeHub()
        let (driver, _, _) = try await joined(hub, key: "d")
        let (viewer, _, _) = try await joined(hub, key: "v", wantControl: false)
        driver.receive(driveJSON(1, 0))
        try await eventually { await robot.lastDrive.throttle == 0.6 }
        let stops = await robot.stopCount
        viewer.receive(#"{"type":"stop"}"#)
        try await eventually { await robot.stopCount > stops }
        #expect(await robot.lastDrive == (0, 0))
        #expect(await hub.driverID != nil)  // the driver keeps the role
        await hub.stop()
    }

    @Test func queuedReversalCannotAcknowledgeAViewerStop() async throws {
        let hub = await makeHub()
        let (driver, reader) = connect(hub)
        driver.receive(#"{"type":"join","v":1,"clientKey":"driver","wantControl":true,"ackStops":true}"#)
        _ = try await reader.next("welcome")
        let (viewer, _, _) = try await joined(hub, key: "viewer", wantControl: false)
        driver.receive(driveJSON(0, -1))
        try await eventually { await robot.lastDrive.turn < 0 }

        viewer.receive(#"{"type":"stop"}"#)
        let first = try await reader.next("estop")
        // The driver pressed the other arrow before the stop reached their browser.
        driver.receive(driveJSON(0, 0))
        driver.receive(driveJSON(0, 1))
        try await Task.sleep(for: .milliseconds(100))
        #expect(await robot.lastDrive.turn == 0)

        let oldID = try #require(first["stopId"] as? Int)
        viewer.receive(#"{"type":"stop"}"#)
        let stop = try await reader.next("estop")
        let id = try #require(stop["stopId"] as? Int)
        driver.receive(#"{"type":"drive","throttle":0,"turn":0,"stopId":\#(oldID)}"#)
        driver.receive(driveJSON(0, 1))
        try await Task.sleep(for: .milliseconds(100))
        #expect(await robot.lastDrive.turn == 0)

        driver.receive(#"{"type":"drive","throttle":0,"turn":0,"stopId":\#(id)}"#)
        driver.receive(driveJSON(0, 1))
        try await eventually { await robot.lastDrive.turn > 0 }

        // The iPad HUD needs the reason each attempted reversal was blocked.
        var reversals: [DriveInputResult] = []
        for await event in hub.events {
            if case .driveInput(let input) = event, input.turn == 1 {
                reversals.append(input.result)
                if input.result == .accepted { break }
            }
        }
        #expect(reversals == [.eStopped, .eStopped, .accepted])
        await hub.stop()
    }

    /// A viewer's `stop` while the driver holds a key: the robot stays stopped although the
    /// driver's browser keeps sending drive, everyone is told, and a neutral drive re-arms.
    @Test func eStopLatchesAndIsBroadcast() async throws {
        let hub = await makeHub()
        let (driver, driverReader, _) = try await joined(hub, key: "d", name: "Dee")
        let (viewer, viewerReader, viewerWelcome) = try await joined(hub, key: "v", wantControl: false, name: "Vic")
        let viewerID = try #require(viewerWelcome["clientId"] as? String)
        let pump = Task {
            while !Task.isCancelled {
                driver.receive(driveJSON(1, 0))
                try? await Task.sleep(for: .milliseconds(50))
            }
        }
        defer { pump.cancel() }
        try await eventually { await robot.lastDrive.throttle == 0.6 }

        viewer.receive(#"{"type":"stop"}"#)
        let estop = try await driverReader.next("estop")
        #expect(estop["by"] as? String == viewerID)
        #expect(estop["byName"] as? String == "Vic")
        #expect(try await viewerReader.next("estop")["by"] as? String == viewerID)
        try await Task.sleep(for: .milliseconds(300))
        #expect(await robot.lastDrive == (0, 0))
        #expect(await hub.robotOutputs() == .stopped)

        // The browser saw `estop`: it halts and sends one neutral drive; then the user presses again.
        pump.cancel()
        driver.receive(driveJSON(0, 0))
        driver.receive(driveJSON(1, 0))
        try await eventually { await robot.lastDrive.throttle == 0.6 }

        // The local operator has a readable name and a stable client ID.
        await hub.emergencyStop()
        let local = try await driverReader.next("estop")
        #expect(local["by"] as? String == "local-ipad")
        #expect(local["byName"] as? String == "Local operator")
        await hub.stop()
    }

    /// The local pad is latched by E-STOP like a browser.
    @Test func eStopLatchesTheLocalPad() async throws {
        let hub = await makeHub()
        await hub.localTakeControl()
        #expect(await hub.localDrive(throttle: 1, turn: 0) == .accepted)
        await hub.emergencyStop()
        #expect(await hub.localDrive(throttle: 1, turn: 0) == .eStopped)
        #expect(await hub.localPole(.up) == .eStopped)
        #expect(await hub.localDrive(throttle: 0, turn: 0) == .accepted)
        #expect(await hub.localDrive(throttle: 1, turn: 0) == .accepted)
        await hub.stop()
    }

    @Test func takeoverAndRelease() async throws {
        let hub = await makeHub()
        let (driver, driverReader, _) = try await joined(hub, key: "d")
        let (viewer, viewerReader, viewerWelcome) = try await joined(hub, key: "v", wantControl: false, name: "Vic")
        let viewerID = try #require(viewerWelcome["clientId"] as? String)

        driver.receive(driveJSON(1, 0))
        try await eventually { await robot.lastDrive.throttle == 0.6 }
        let stops = await robot.stopCount
        viewer.receive(#"{"type":"takeControl"}"#)

        let demoted = try await driverReader.next("role")
        #expect(demoted["role"] as? String == "viewer")
        #expect(demoted["driverId"] as? String == viewerID)
        #expect(demoted["driverName"] as? String == "Vic")
        #expect(demoted["reason"] as? String == "takeover")
        let promoted = try await viewerReader.next("role")
        #expect(promoted["role"] as? String == "driver")
        try await eventually { await robot.stopCount > stops }  // handoff stop
        #expect(await robot.lastDrive == (0, 0))

        // The old driver can't drive any more.
        driver.receive(driveJSON(1, 0))
        #expect(try await driverReader.next("error")["code"] as? String == "not_driver")

        viewer.receive(#"{"type":"releaseControl"}"#)
        #expect(try await driverReader.next("role")["reason"] as? String == "released")
        #expect(await hub.driverID == nil)
        await hub.stop()
    }

    @Test func takeoverDisabled() async throws {
        let hub = await makeHub(config: HubConfig(allowTakeover: false, requireCode: false))
        _ = try await joined(hub, key: "d")
        let (viewer, reader, _) = try await joined(hub, key: "v", wantControl: false)
        viewer.receive(#"{"type":"takeControl"}"#)
        #expect(try await reader.next("error")["code"] as? String == "takeover_disabled")
        await hub.stop()
    }

    @Test func reconnectReclaimsDriver() async throws {
        let hub = await makeHub()
        let (driver, _, _) = try await joined(hub, key: "tab-1")
        let (_, viewerReader, _) = try await joined(hub, key: "tab-2", wantControl: false)
        driver.drop()
        #expect(try await viewerReader.next("role")["reason"] as? String == "left")

        let (_, _, welcome) = try await joined(hub, key: "tab-1", wantControl: false)
        #expect(welcome["role"] as? String == "driver")
        let role = try await viewerReader.next("role")
        #expect(role["reason"] as? String == "reclaimed")
        #expect(role["driverId"] as? String == welcome["clientId"] as? String)
        await hub.stop()
    }

    enum Interruption: CaseIterable { case none, stop, takeover, robotDisconnect }

    @Test(arguments: Interruption.allCases)
    func rotationReclaimStopsUntilTheDriverReturns(interruption: Interruption) async throws {
        let hub = await makeHub()
        let (driver, _, first) = try await joined(hub, key: "spinner")
        let (viewer, reader, _) = try await joined(hub, key: "viewer", wantControl: false)
        driver.receive(#"{"type":"drive","throttle":0,"turn":-1,"motionId":73}"#)
        try await eventually { await robot.lastDrive.turn < 0 }
        driver.drop()
        _ = try await reader.next("role")
        try await eventually { await robot.lastDrive.turn == 0 }
        switch interruption {
        case .none:
            break
        case .stop:
            viewer.receive(#"{"type":"stop"}"#)
            _ = try await reader.next("estop")
        case .takeover:
            viewer.receive(#"{"type":"takeControl"}"#)
            _ = try await reader.next("role")
            viewer.receive(#"{"type":"releaseControl"}"#)
            _ = try await reader.next("role")
        case .robotDisconnect:
            let original = await robot.status
            await robot.setStatus(.disconnected)
            try await eventually { await !hub.currentStatus().robot.connected }
            await robot.setStatus(original)
            try await eventually { await hub.currentStatus().robot.connected }
        }
        let (next, _, welcome) = try await joined(hub, key: "spinner")
        let resume = welcome["resumeRotation"] as? JSONObject
        #expect(await robot.lastDrive.turn == 0)
        if interruption != .none {
            #expect(resume == nil)
        } else {
            #expect(resume?["clientId"] as? String == first["clientId"] as? String)
            #expect(resume?["motionId"] as? Int == 73)
            let remaining = try #require(resume?["remainingMs"] as? Int)
            #expect((1...5000).contains(remaining))
            next.receive(#"{"type":"drive","throttle":0,"turn":-1,"motionId":74,"resumeFrom":73}"#)
            try await eventually { await robot.lastDrive.turn < 0 }
        }
        await hub.stop()
    }

    enum Backlog: CaseIterable { case refresh, videoPause, manualStop }

    @Test(arguments: Backlog.allCases)
    func queuedCommandsCannotRestartOrExtendRotation(backlog: Backlog) async throws {
        let hub = await makeHub()
        let (driver, reader, _) = try await joined(hub, key: "spinner")
        driver.receive(#"{"type":"drive","throttle":0,"turn":1,"motionId":73}"#)
        try await eventually { await robot.lastDrive.turn > 0 }
        try await eventually { await robot.lastDrive.turn == 0 }
        driver.receive(#"{"type":"drive","throttle":0,"turn":1,"motionId":73,"refreshOnly":true}"#)
        #expect(try await reader.next("error")["code"] as? String == "motion_expired")
        switch backlog {
        case .refresh: break
        case .videoPause:
            driver.receive(#"{"type":"drive","throttle":0,"turn":0,"motionId":73}"#)
        case .manualStop:
            driver.receive(#"{"type":"drive","throttle":0,"turn":0}"#)
        }
        driver.receive(#"{"type":"ping","t":1}"#)
        _ = try await reader.next("pong")
        #expect(await robot.lastDrive.turn == 0)
        let (_, _, welcome) = try await joined(hub, key: "spinner")
        let resume = welcome["resumeRotation"] as? JSONObject
        if backlog == .manualStop {
            #expect(resume == nil)
        } else {
            #expect(resume?["motionId"] as? Int == 73)
            let remaining = try #require(resume?["remainingMs"] as? Int)
            #expect((1...4600).contains(remaining))
        }
        await hub.stop()
    }

    @Test(arguments: [true, false])
    func rotationResumeWaitsForDriverVideo(browserReadyFirst: Bool) async throws {
        let media = FakeMedia()
        let hub = await makeHub(media: media, config: HubConfig(requireCode: false, requireVideoForDriving: true))
        let (driver, _, first) = try await joined(hub, key: "spinner")
        let id = ClientID(try #require(first["clientId"] as? String))
        media.emit(.peerState(id, .connected))
        try await eventually { await hub.clients().first?.mediaState == .connected }
        driver.receive(#"{"type":"drive","throttle":0,"turn":-1,"motionId":73}"#)
        try await eventually { await robot.lastDrive.turn < 0 }
        driver.drop()
        try await eventually { await hub.driverID == nil }
        let (next, reader, welcome) = try await joined(hub, key: "spinner")
        let nextID = ClientID(try #require(welcome["clientId"] as? String))
        let status = try #require(welcome["status"] as? JSONObject)
        #expect((status["session"] as? JSONObject)?["driverVideoConnected"] as? Bool == false)
        let restart = #"{"type":"drive","throttle":0,"turn":-1,"motionId":74,"resumeFrom":73}"#
        if browserReadyFirst {
            next.receive(restart)
            next.receive(#"{"type":"drive","throttle":0,"turn":-1,"motionId":74,"refreshOnly":true}"#)
            next.receive(#"{"type":"ping","t":1}"#)
            _ = try await reader.next("pong")
            #expect(await robot.lastDrive.turn == 0)
        }
        media.emit(.peerState(nextID, .connected))
        try await eventually {
            reader.all("status").contains {
                ($0["session"] as? JSONObject)?["driverVideoConnected"] as? Bool == true
            }
        }
        #expect(await robot.lastDrive.turn == 0)
        next.receive(restart)
        try await eventually { await robot.lastDrive.turn < 0 }
        await hub.stop()
    }

    @Test(arguments: [true, false])
    func reconnectAfterVideoRefusesRestart(paused: Bool) async throws {
        let media = FakeMedia()
        let hub = await makeHub(media: media, config: HubConfig(requireCode: false, requireVideoForDriving: true))
        let (driver, _, first) = try await joined(hub, key: "spinner")
        let id = ClientID(try #require(first["clientId"] as? String))
        media.emit(.peerState(id, .connected))
        try await eventually { await hub.currentStatus().session.driverVideoConnected }
        driver.receive(#"{"type":"drive","throttle":0,"turn":-1,"motionId":73}"#)
        try await eventually { await robot.lastDrive.turn < 0 }

        let (next, reader, welcome) = try await joined(hub, key: "spinner")
        let offer = try #require(welcome["resumeRotation"] as? JSONObject)
        let remaining = try #require(offer["remainingMs"] as? Int)
        next.receive(#"{"type":"drive","throttle":0,"turn":-1,"motionId":74,"resumeFrom":73}"#)
        next.receive(paused ? #"{"type":"drive","throttle":0,"turn":0,"motionId":74}"# : driveJSON(0, 0))
        next.receive(#"{"type":"ping","t":1}"#)
        _ = try await reader.next("pong")
        #expect(await robot.lastDrive.turn == 0)
        next.drop()
        try await eventually { await hub.driverID == nil }
        let (retry, _, greeting) = try await joined(hub, key: "spinner")
        if paused {
            let original = try #require(greeting["resumeRotation"] as? JSONObject)
            #expect(original["clientId"] as? String == first["clientId"] as? String)
            #expect(original["motionId"] as? Int == 73)
            #expect(try #require(original["remainingMs"] as? Int) < remaining)
            let retryID = ClientID(try #require(greeting["clientId"] as? String))
            media.emit(.peerState(retryID, .connected))
            try await eventually { await hub.currentStatus().session.driverVideoConnected }
            retry.receive(#"{"type":"drive","throttle":0,"turn":-1,"motionId":75,"resumeFrom":73}"#)
            try await eventually { await robot.lastDrive.turn < 0 }
        } else {
            #expect(greeting["resumeRotation"] == nil)
        }
        await hub.stop()
    }

    @Test func delayedRotationResumeExpiresOnTheIPad() async throws {
        var timings = HubTimings.fast
        timings.rotationResumeWindow = .milliseconds(500)
        let hub = await makeHub(timings: timings)
        let (driver, _, _) = try await joined(hub, key: "spinner")
        driver.receive(#"{"type":"drive","throttle":0,"turn":1,"motionId":73}"#)
        try await eventually { await robot.lastDrive.turn > 0 }
        driver.drop()
        try await eventually { await hub.driverID == nil }
        let (next, reader, welcome) = try await joined(hub, key: "spinner")
        #expect(welcome["resumeRotation"] != nil)
        try await Task.sleep(for: timings.rotationResumeWindow)
        next.receive(#"{"type":"drive","throttle":0,"turn":1,"motionId":74,"resumeFrom":73}"#)
        next.receive(#"{"type":"ping","t":1}"#)
        _ = try await reader.next("pong")
        #expect(reader.all("error").first?["code"] as? String == "motion_expired")
        try await Task.sleep(for: .milliseconds(100))
        #expect(await robot.lastDrive.turn == 0)
        await hub.stop()
    }

    @Test func sameKeyReplacesOldSocket() async throws {
        let hub = await makeHub()
        let (old, _, _) = try await joined(hub, key: "tab-1")
        let (_, _, welcome) = try await joined(hub, key: "tab-1")
        #expect(welcome["role"] as? String == "driver")
        try await eventually { old.closeCode == HubCloseCode.replaced }
        #expect(await hub.clients().count == 1)
        await hub.stop()
    }

    @Test func silentClientTimesOut() async throws {
        var timings = HubTimings.fast
        timings.livenessTimeout = .milliseconds(300)
        let hub = await makeHub(timings: timings)
        let (transport, reader, _) = try await joined(hub, key: "k")
        // Pings keep it alive.
        for _ in 0..<6 {
            transport.receive(#"{"type":"ping","t":0}"#)
            try await Task.sleep(for: .milliseconds(100))
        }
        #expect(transport.closeCode == nil)
        _ = try await reader.next("pong")
        try await eventually(timeout: .seconds(2)) { transport.closeCode == HubCloseCode.timeout }
        #expect(await hub.clients().isEmpty)

        // A connection that never joins is closed too.
        let (silent, _) = connect(hub)
        try await eventually(timeout: .seconds(2)) { silent.closeCode == HubCloseCode.timeout }
        await hub.stop()
    }

    @Test func statusFanOutIncludesRobotChanges() async throws {
        let hub = await makeHub()
        let (_, reader, _) = try await joined(hub, key: "k")
        _ = try await reader.next("status")  // periodic
        await robot.setStatus(RobotStatus(connected: true, battery: 0.25, kickstand: .deployed))
        var found = false
        for _ in 0..<20 where !found {
            let status = try await reader.next("status")
            let robot = status["robot"] as? JSONObject
            found = robot?["battery"] as? Double == 0.25 && robot?["kickstand"] as? String == "deployed"
        }
        #expect(found)
        await hub.stop()
    }

    @Test func robotDisconnectStopsAndRefusesDrive() async throws {
        let hub = await makeHub()
        let (driver, reader, _) = try await joined(hub, key: "d")
        driver.receive(driveJSON(1, 0))
        try await eventually { await robot.lastDrive.throttle == 0.6 }
        let stops = await robot.stopCount
        await robot.setStatus(RobotStatus(connected: false))
        try await eventually { await robot.stopCount > stops }
        driver.receive(driveJSON(1, 0))
        #expect(try await reader.next("error")["code"] as? String == "robot_disconnected")
        await hub.stop()
    }

    @Test func kickstandAndPole() async throws {
        let hub = await makeHub()
        let (driver, _, _) = try await joined(hub, key: "d")
        driver.receive(#"{"type":"kickstand","action":"deploy"}"#)
        // Parking latches like E-STOP: a held key's drive is ignored until a neutral drive.
        driver.receive(driveJSON(1, 0))
        driver.receive(#"{"type":"pole","action":"up"}"#)
        try await eventually { await robot.kickstandCalls == [.deploy] }
        try await Task.sleep(for: .milliseconds(100))
        #expect(await robot.lastDrive == (0, 0))
        #expect(await robot.poleActions.contains(.up) == false)
        driver.receive(driveJSON(0, 0))
        driver.receive(#"{"type":"pole","action":"up"}"#)
        try await eventually { await robot.poleActions.contains(.up) }
        // Without refresh the pole stops after 600 ms.
        try await eventually(timeout: .seconds(2)) { await robot.poleActions.last == .stop }
        await hub.stop()
    }

    // MARK: Media

    @Test func offerWithoutMediaIsUnavailable() async throws {
        let hub = await makeHub(media: nil)
        let (transport, reader, _) = try await joined(hub, key: "k")
        transport.receive(#"{"type":"offer","sdp":"v=0"}"#)
        #expect(try await reader.next("error")["code"] as? String == "media_unavailable")
        await hub.stop()
    }

    @Test func offerAnswerAndIce() async throws {
        let media = FakeMedia()
        let hub = await makeHub(media: media)
        let (transport, reader, welcome) = try await joined(hub, key: "k")
        let id = ClientID(try #require(welcome["clientId"] as? String))
        transport.receive(#"{"type":"offer","sdp":"o1"}"#)
        transport.receive(#"{"type":"ice","candidate":{"candidate":"c1","sdpMid":"0","sdpMLineIndex":0}}"#)
        transport.receive(#"{"type":"ice","candidate":null}"#)
        #expect(try await reader.next("answer")["sdp"] as? String == "answer-for-o1")
        // The engine's local candidate may arrive before or after the answer.
        try await eventually { !reader.all("ice").isEmpty }
        #expect((reader.all("ice").first?["candidate"] as? JSONObject)?["sdpMid"] as? String == "0")
        try await eventually { media.calls.candidates.count == 2 }
        #expect(media.calls.candidates.map(\.0) == [id, id])
        #expect(media.calls.candidates.last?.1 == nil)
        #expect(media.calls.drivers.last == id)

        transport.drop()
        try await eventually { media.calls.left.contains(id) }
        await hub.stop()
    }

    /// A slow media engine doesn't hold up the same client's `stop`, and its `ice` still waits
    /// for the `offer`.
    @Test func stopDoesNotWaitForOwnOffer() async throws {
        let media = FakeMedia()
        media.setOfferDelay(.seconds(2))
        let hub = await makeHub(media: media, config: HubConfig(requireCode: false, requireVideoForDriving: false))
        let (driver, reader, _) = try await joined(hub, key: "d")
        driver.receive(driveJSON(1, 0))
        try await eventually { await robot.lastDrive.throttle == 0.6 }
        driver.receive(#"{"type":"offer","sdp":"o1"}"#)
        driver.receive(#"{"type":"ice","candidate":{"candidate":"c1","sdpMid":"0","sdpMLineIndex":0}}"#)
        try await eventually { media.calls.offers.count == 1 }
        let stops = await robot.stopCount
        driver.receive(#"{"type":"stop"}"#)
        try await eventually(timeout: .milliseconds(500), "stop while the offer is pending") {
            await robot.stopCount > stops
        }
        _ = try await reader.next("estop", timeout: .milliseconds(200))
        #expect(media.calls.candidates.isEmpty)
        #expect(try await reader.next("answer", timeout: .seconds(4))["sdp"] as? String == "answer-for-o1")
        try await eventually { media.calls.candidates.count == 1 }
        #expect(media.calls.order == ["offer o1", "answered o1", "ice"])
        await hub.stop()
    }

    @Test func mediaFullAndFailed() async throws {
        let media = FakeMedia()
        let hub = await makeHub(media: media, config: HubConfig(requireCode: false, maxMediaPeers: 1))
        let (a, aReader, _) = try await joined(hub, key: "a")
        let (b, bReader, _) = try await joined(hub, key: "b")
        a.receive(#"{"type":"offer","sdp":"x"}"#)
        _ = try await aReader.next("answer")
        b.receive(#"{"type":"offer","sdp":"y"}"#)
        #expect(try await bReader.next("error")["code"] as? String == "media_full")

        media.failNextOffers(with: .offerFailed("boom"))
        a.receive(#"{"type":"offer","sdp":"z"}"#)
        let error = try await aReader.next("error")
        #expect(error["code"] as? String == "offer_failed")
        #expect(error["message"] as? String == "boom")
        media.failNextOffers(with: .full)
        b.receive(#"{"type":"offer","sdp":"y"}"#)
        #expect(try await bReader.next("error")["code"] as? String == "media_full")
        await hub.stop()
    }

    @Test func lateHandoffStopCannotRevokeNewDriverVideo() async throws {
        let media = FakeMedia()
        let hub = await makeHub(media: media, config: HubConfig(requireCode: false, congressMode: true))
        let (a, aReader, _) = try await joined(hub, key: "a")
        let (b, bReader, _) = try await joined(hub, key: "b")
        a.receive(#"{"type":"offer","sdp":"initial","shareCamera":true}"#)
        _ = try await aReader.next("answer")
        #expect(await hub.clients().first?.sharesCamera == true)

        let stops = await robot.stopCount
        let gate = await robot.pauseNextStop()
        defer { gate.finish() }
        b.receive(#"{"type":"takeControl"}"#)
        try await eventually { await robot.stopCount > stops }
        // The old video track still exists, but the display must already have hidden it.
        #expect(media.calls.drivers.count == 1)
        #expect(await hub.clients().allSatisfy { !$0.sharesCamera })
        a.receive(#"{"type":"takeControl"}"#)
        _ = try await aReader.next("role")
        _ = try await aReader.next("role")
        #expect(await hub.clients().allSatisfy { !$0.sharesCamera })
        a.receive(#"{"type":"offer","sdp":"fresh","shareCamera":true}"#)
        _ = try await aReader.next("answer")
        #expect(media.calls.cameraOffers == ["initial", "fresh"])
        #expect(await hub.clients().first?.sharesCamera == true)
        let current = await hub.driverID
        #expect(media.calls.drivers == [current, current])
        gate.finish()
        b.receive(#"{"type":"ping","t":1}"#)
        _ = try await bReader.next("pong")
        #expect(media.calls.drivers == [current, current])
        a.receive(#"{"type":"displayText","text":"Back to text"}"#)
        try await eventually { await hub.clients().first?.sharesCamera == false }
        await hub.stop()
    }

    @Test func congressVideoRequiresOptInDuringTheSameTurnAsDriver() async throws {
        let media = FakeMedia()
        let hub = await makeHub(media: media, config: HubConfig(requireCode: false, congressMode: true))
        let (driver, reader, _) = try await joined(hub, key: "driver")

        // Hold the queue while this driver gives up control and takes it back.
        media.setOfferDelay(.milliseconds(500))
        driver.receive(#"{"type":"offer","sdp":"legacy"}"#)
        try await eventually { media.calls.offers.count == 1 }
        driver.receive(#"{"type":"offer","sdp":"old","shareCamera":true}"#)
        driver.receive(#"{"type":"releaseControl"}"#)
        driver.receive(#"{"type":"offer","sdp":"viewer","shareCamera":true}"#)
        driver.receive(#"{"type":"takeControl"}"#)
        driver.receive(#"{"type":"offer","sdp":"revoked","shareCamera":true}"#)
        driver.receive(#"{"type":"displayText","text":"Earlier message"}"#)
        driver.receive(#"{"type":"offer","sdp":"fresh","shareCamera":true}"#)
        _ = try await reader.next("role")
        _ = try await reader.next("role")
        media.setOfferDelay(.zero)
        for _ in 0..<5 { _ = try await reader.next("answer") }
        #expect(media.calls.cameraOffers == ["fresh"])
        #expect(await hub.clients().first?.sharesCamera == true)
        driver.receive(#"{"type":"returnToText"}"#)
        driver.receive(#"{"type":"ping","t":1}"#)
        _ = try await reader.next("pong")
        #expect(await hub.clients().first?.sharesCamera == false)
        #expect(await hub.clients().first?.displayText == "Earlier message")
        await hub.stop()
    }

    @Test func congressMessageBelongsToCurrentDriver() async throws {
        let hub = await makeHub(config: HubConfig(requireCode: false, congressMode: true))
        let (driver, _, _) = try await joined(hub, key: "d")
        let (viewer, reader, _) = try await joined(hub, key: "v")
        driver.receive(#"{"type":"displayText","text":" Hi 40C3! "}"#)
        try await eventually { await hub.clients().first?.displayText == "Hi 40C3!" }
        viewer.receive(#"{"type":"displayText","text":"ignore me"}"#)
        #expect(try await reader.next("error")["code"] as? String == "not_driver")
        #expect(await hub.clients().first?.displayText == "Hi 40C3!")
        viewer.receive(#"{"type":"takeControl"}"#)
        _ = try await reader.next("role")
        #expect(await hub.clients().allSatisfy { $0.displayText.isEmpty })
        viewer.receive(#"{"type":"displayText","text":"hello"}"#)
        try await eventually { await hub.clients().last?.displayText == "hello" }
        viewer.receive(#"{"type":"displayText","text":""}"#)
        try await eventually { await hub.clients().last?.displayText == "" }
        await hub.stop()
    }

    @Test func stoppingCameraOnlyMediaReleasesPeerWithoutLeaving() async throws {
        let media = FakeMedia()
        let hub = await makeHub(media: media, config: HubConfig(requireCode: false, congressMode: true))
        let (driver, reader, _) = try await joined(hub, key: "d")
        let id = try #require(await hub.driverID)
        driver.receive(#"{"type":"offer","sdp":"camera","shareCamera":true}"#)
        _ = try await reader.next("answer")
        #expect(await hub.currentStatus().session.mediaPeers == 1)
        driver.receive(#"{"type":"stopMedia"}"#)
        try await eventually { media.calls.left == [id] }
        #expect(await hub.currentStatus().session.mediaPeers == 0)
        #expect(await hub.clients().first?.sharesCamera == false)
        #expect(await hub.driverID == id)
        await hub.stop()
    }

    @Test func congressAudioUpdatesCurrentSessionWithoutEndingTheTurn() async throws {
        var config = HubConfig(requireCode: false, congressMode: true)
        let hub = await makeHub(config: config)
        let (driver, reader, welcome) = try await joined(hub, key: "d")
        let status = try #require(welcome["status"] as? JSONObject)
        let session = try #require(status["session"] as? JSONObject)
        #expect(session["audioEnabled"] as? Bool == false)
        let id = await hub.driverID
        driver.receive(#"{"type":"displayText","text":"Hello"}"#)
        try await eventually { await hub.clients().first?.displayText == "Hello" }

        for enabled in [true, false] {
            config.congressAudio = enabled
            await hub.updateConfig(config)
            try await eventually {
                let latest = reader.all("status").last?["session"] as? JSONObject
                return latest?["audioEnabled"] as? Bool == enabled
            }
            #expect(await hub.driverID == id)
            #expect(await hub.clients().first?.displayText == "Hello")
        }
        config.congressMode = false
        await hub.updateConfig(config)
        #expect(await hub.currentStatus().session.audioEnabled)
        await hub.stop()
    }

    @Test func congressModeChangeEndsTheSessionAndRestoresVideoRequirement() async throws {
        let hub = await makeHub(media: FakeMedia(), config: HubConfig(requireCode: false, congressMode: true))
        let (driver, _, _) = try await joined(hub, key: "d")
        driver.receive(#"{"type":"displayText","text":"Hello"}"#)
        try await eventually { await hub.clients().first?.displayText == "Hello" }
        driver.receive(driveJSON(1, 0))
        try await eventually { await robot.lastDrive.throttle > 0 }
        await hub.updateConfig(HubConfig(requireCode: false))
        #expect(await robot.lastDrive.throttle == 0)
        #expect(await hub.clients().isEmpty)
        #expect(driver.closeCode == HubCloseCode.serverStopping)
        let (next, reader, _) = try await joined(hub, key: "d")
        next.receive(#"{"type":"displayText","text":"Hello"}"#)
        #expect(try await reader.next("error")["code"] as? String == "bad_message")
        next.receive(driveJSON(1, 0))
        for await event in hub.events {
            if case .driveInput(let input) = event, input.from == (await hub.driverID) {
                #expect(input.result == .videoRequired)
                break
            }
        }
        await hub.stop()
    }

    @Test func switchingBackDuringCongressTeardownKeepsNormalVideoRequirement() async throws {
        let (resume, gate) = AsyncStream.makeStream(of: Void.self)
        defer { gate.finish() }
        let media = FakeMedia { for await _ in resume {} }
        let normal = HubConfig(requireCode: false)
        let hub = await makeHub(media: media, config: normal)
        let (driver, reader, _) = try await joined(hub, key: "d")
        driver.receive(#"{"type":"offer","sdp":"x"}"#)
        _ = try await reader.next("answer")

        let enable = Task { await hub.updateConfig(HubConfig(requireCode: false, congressMode: true)) }
        try await eventually { !media.calls.left.isEmpty }
        await hub.updateConfig(normal)
        let early = FakeTransport()
        early.drop()
        await hub.serve(early, secure: true)
        #expect(early.closeCode == HubCloseCode.serverStopping)
        gate.finish()
        await enable.value

        let (next, _, _) = try await joined(hub, key: "d")
        next.receive(driveJSON(1, 0))
        for await event in hub.events {
            if case .driveInput(let input) = event {
                #expect(input.result == .videoRequired)
                break
            }
        }
        await hub.stop()
    }

    @Test func congressAllowsMotionWithoutMedia() async throws {
        let hub = await makeHub(media: FakeMedia(), config: HubConfig(requireCode: false, congressMode: true))
        let (driver, _, welcome) = try await joined(hub, key: "d")
        let status = try #require(welcome["status"] as? JSONObject)
        let session = try #require(status["session"] as? JSONObject)
        #expect(session["congressMode"] as? Bool == true)
        driver.receive(driveJSON(1, 0))
        try await eventually { await robot.lastDrive.throttle == 0.6 }
        driver.receive(#"{"type":"pole","action":"up"}"#)
        try await eventually { await robot.poleActions.contains(.up) }
        await hub.stop()
    }

    @Test func requireVideoForDriving() async throws {
        let media = FakeMedia()
        let hub = await makeHub(media: media, config: HubConfig(requireCode: false, requireVideoForDriving: true))
        let (driver, _, welcome) = try await joined(hub, key: "d")
        let status = try #require(welcome["status"] as? JSONObject)
        #expect((status["session"] as? JSONObject)?["requireVideo"] as? Bool == true)
        let id = ClientID(try #require(welcome["clientId"] as? String))

        driver.receive(driveJSON(1, 0))
        try await Task.sleep(for: .milliseconds(150))
        #expect(await robot.lastDrive.throttle == 0)

        media.emit(.peerState(id, .connected))
        try await eventually { await hub.clients().first?.mediaState == .connected }
        driver.receive(driveJSON(1, 0))
        try await eventually { await robot.lastDrive.throttle == 0.6 }

        let stops = await robot.stopCount
        media.emit(.peerState(id, .disconnected))
        try await eventually { await robot.stopCount > stops }
        driver.receive(driveJSON(1, 0))
        try await Task.sleep(for: .milliseconds(150))
        #expect(await robot.lastDrive.throttle == 0)
        // The pole doesn't move without video either.
        driver.receive(#"{"type":"pole","action":"up"}"#)
        try await Task.sleep(for: .milliseconds(150))
        #expect(!(await robot.poleActions.contains(.up)))
        await hub.stop()
    }

    // MARK: Local pad and events

    @Test func localPadTakesControlAndDrives() async throws {
        let hub = await makeHub(config: HubConfig(allowTakeover: false, requireCode: false))
        let (_, reader, _) = try await joined(hub, key: "d")
        #expect(await hub.localDrive(throttle: 1, turn: 0) == .notDriver)

        await hub.localTakeControl()  // allowed even with takeover off
        let role = try await reader.next("role")
        #expect(role["driverId"] as? String == "local-ipad")
        #expect(role["driverName"] as? String == "Local operator")
        #expect(role["role"] as? String == "viewer")

        #expect(await hub.localDrive(throttle: 1, turn: 1) == .accepted)
        try await eventually { await robot.lastDrive == (0.6, 0.7) }
        #expect(await hub.localPole(.up) == .accepted)
        try await eventually { await robot.poleActions.contains(.up) }

        let stops = await robot.stopCount
        await hub.emergencyStop()
        try await eventually { await robot.stopCount > stops }
        #expect(await robot.lastDrive == (0, 0))

        await hub.localReleaseControl()
        #expect(try await reader.next("role")["reason"] as? String == "released")
        #expect(await hub.clients().map(\.isLocal) == [false])
        await hub.stop()
    }

    @Test func hubEvents() async throws {
        let hub = await makeHub()
        let events = Task {
            var seen: [String] = []
            for await event in hub.events {
                switch event {
                case .driverChanged(let driver, let reason): seen.append("driver:\(driver?.name ?? "-"):\(reason.rawValue)")
                case .emergencyStop: seen.append("stop")
                default: break
                }
                if seen.count == 3 { break }
            }
            return seen
        }
        let (driver, _, _) = try await joined(hub, key: "d", name: "Dee")
        driver.receive(#"{"type":"stop"}"#)
        try await Task.sleep(for: .milliseconds(50))
        driver.drop()
        #expect(await events.value == ["driver:Dee:joined", "stop", "driver:-:left"])
        await hub.stop()
    }

    @Test func stopClosesEveryoneAndStopsRobot() async throws {
        let hub = await makeHub()
        let (a, _, _) = try await joined(hub, key: "a")
        let (b, _, _) = try await joined(hub, key: "b")
        let stops = await robot.stopCount
        await hub.stop()
        #expect(a.closeCode == HubCloseCode.serverStopping)
        #expect(b.closeCode == HubCloseCode.serverStopping)
        #expect(await robot.stopCount > stops)
        #expect(await hub.clients().isEmpty)

        // Not running: new clients are turned away. Restart works.
        let (late, _) = connect(hub)
        try await eventually { late.closeCode == HubCloseCode.serverStopping }
        await hub.start()
        _ = try await joined(hub, key: "c")
        await hub.stop()
    }

    @Test func updateConfigChangesLimits() async throws {
        let hub = await makeHub()
        await hub.updateConfig(HubConfig(maxSpeed: 0.3, maxTurn: 0.2, requireCode: false))
        let (driver, _, welcome) = try await joined(hub, key: "d")
        #expect((welcome["limits"] as? JSONObject)?["maxSpeed"] as? Double == 0.3)
        driver.receive(driveJSON(1, 1))
        try await eventually { await robot.lastDrive == (0.3, 0.2) }
        await hub.stop()
    }
}
