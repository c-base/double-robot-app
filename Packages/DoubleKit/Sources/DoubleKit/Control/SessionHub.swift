import Foundation

/// Routes control messages between clients, the robot (through `DriveLoop`) and the media engine.
///
/// - Each client is served by `serve(_:secure:)`, one serial loop per client. `offer` and `ice`
///   go to a second serial queue per client, so an `offer` is still handled before that client's
///   `ice`, but a slow media engine never delays the client's `stop` or `drive`. The hub never
///   waits on a socket: replies go into the client's FIFO outbox.
/// - `stop` from anyone (and the app's `emergencyStop()`) latches: the robot stays stopped until
///   the driver sends a neutral drive, and every client gets an `estop` message.
/// - The hub is an actor and actors are reentrant: every handler re-checks that the client is
///   still there (and still the driver) after each `await`.
/// - Status goes to every joined client at 2 Hz and whenever it changes.
/// - Every exit path stops the robot: driver leaves or changes, `stop` from anyone, the driver's
///   video drops with `requireVideoForDriving`, the robot disconnects, `stop()`.
public actor SessionHub {
    public typealias IPadStatusProvider = @Sendable () async -> IPadStatus

    private enum DriverCamera: Equatable {
        case off
        case pending(UUID)
        case sharing
    }

    private struct Connection {
        let transport: any ClientTransport
        let secure: Bool
        var joined = false
        var ackStops = false
        var pendingStopID: Int?
        var displayText = ""
        var camera = DriverCamera.off
        var name: String?
        var lastSeen: ContinuousClock.Instant
        /// An offer was accepted (or is being handled) and the client hasn't left.
        var hasMedia = false
        var mediaState: MediaPeerState?
        var lastErrorAt: [ErrorCode: ContinuousClock.Instant] = [:]

        var countsAsMediaPeer: Bool { hasMedia && mediaState != .closed && mediaState != .failed }
    }

    private struct Rotation {
        let client: ClientID
        let motion: Int
        let turn: Double
        let until: ContinuousClock.Instant
        // A restart refused for missing video can be paused under its new ID.
        var attemptedRestart: (client: ClientID, motion: Int)?

        func matchesPause(from id: ClientID, motionId: Int?) -> Bool {
            guard let motionId else { return false }
            return (client == id && motion == motionId)
                || (attemptedRestart?.client == id && attemptedRestart?.motion == motionId)
        }
    }

    private let robot: any RobotController
    private let media: (any MediaSignaling)?
    private let ipadStatusProvider: IPadStatusProvider
    private let timings: HubTimings
    private let driveLoop: DriveLoop
    public private(set) var config: HubConfig
    private var roster: SessionRoster
    private var connections: [ClientID: Connection] = [:]
    private var robotStatus = RobotStatus.disconnected
    private var ipadStatus = IPadStatus()
    private var lastBroadcast: StatusPayload?
    public private(set) var isRunning = false
    private var backgroundTasks: [Task<Void, Never>] = []
    private var mediaConsumer: Task<Void, Never>?
    private var clientCounter = 0
    private var lockoutLogged = false
    private var changingMode = false
    private var driverGeneration = 0
    private var stopID = 0
    // A reconnect may identify the previous turn. The drive loop still stops on socket loss.
    private var lastRotation: Rotation?

    /// Events for the app UI. One consumer; the oldest events are dropped if it falls behind.
    public nonisolated let events: AsyncStream<HubEvent>
    private nonisolated let eventSink: AsyncStream<HubEvent>.Continuation

    /// - Parameters:
    ///   - robot: the robot. The hub doesn't start or shut it down.
    ///   - media: the app's `MediaEngine`; `nil` answers every `offer` with `media_unavailable`.
    ///   - ipadStatus: read at 2 Hz for `status.ipad`. The app supplies one that reads `UIDevice`
    ///     on the main actor; the default reports only `ProcessInfo.thermalState`.
    public init(
        robot: any RobotController,
        media: (any MediaSignaling)? = nil,
        config: HubConfig = HubConfig(),
        timings: HubTimings = HubTimings(),
        ipadStatus: @escaping IPadStatusProvider = SessionHub.processInfoStatus
    ) {
        self.robot = robot
        self.media = media
        self.config = config
        self.timings = timings
        ipadStatusProvider = ipadStatus
        roster = SessionRoster(reclaimGrace: timings.reclaimGrace)
        driveLoop = DriveLoop(
            robot: robot,
            limits: Self.driveLimits(config: config, timings: timings, hasMedia: media != nil),
            interval: timings.driveInterval
        )
        (events, eventSink) = AsyncStream.makeStream(of: HubEvent.self, bufferingPolicy: .bufferingNewest(256))
    }

    deinit {
        mediaConsumer?.cancel()
        for task in backgroundTasks { task.cancel() }
        eventSink.finish()
    }

    @Sendable public static func processInfoStatus() async -> IPadStatus {
        IPadStatus(thermalState: ProcessInfo.processInfo.thermalState)
    }

    // MARK: Lifecycle

    /// Starts the drive loop, the robot status subscription and the status/liveness ticker.
    /// Clients can be served only while running. Safe to call again after `stop()`.
    public func start() async {
        guard !isRunning else { return }
        isRunning = true
        startMediaConsumerIfNeeded()
        await driveLoop.setLimits(Self.driveLimits(config: config, timings: timings, hasMedia: media != nil))
        await driveLoop.start()

        let robot = robot
        backgroundTasks.append(Task { [weak self] in
            let updates = await robot.statusUpdates()
            for await status in updates {
                guard let self else { return }
                await self.robotStatusChanged(status)
            }
        })
        let interval = timings.statusInterval
        backgroundTasks.append(Task { [weak self] in
            let clock = ContinuousClock()
            while !Task.isCancelled {
                do { try await clock.sleep(for: interval) } catch { return }
                guard let self else { return }
                await self.periodic()
            }
        })
        ipadStatus = await ipadStatusProvider()
    }

    /// Closes every client, forgets the driver and stops the robot.
    public func stop() async {
        guard isRunning else { return }
        isRunning = false
        for task in backgroundTasks { task.cancel() }
        backgroundTasks = []
        await closeSessions()
        await driveLoop.stop()
    }

    private func closeSessions() async {
        lastRotation = nil
        let gone = connections
        connections = [:]
        for connection in gone.values {
            connection.transport.close(code: HubCloseCode.serverStopping, reason: "server stopping")
        }
        roster.clearMembers()
        driverGeneration += 1
        lastBroadcast = nil
        emitClients()
        eventSink.yield(.driverChanged(driver: nil, reason: .left))
        await driveLoop.setDriver(nil)
        if let media {
            for (id, connection) in gone where connection.hasMedia { await media.clientDidLeave(id) }
            await media.driverDidChange(nil)
        }
    }

    // MARK: Settings and snapshots

    public func updateConfig(_ config: HubConfig) async {
        let modeChanged = self.config.congressMode != config.congressMode
        self.config = config
        // While teardown is suspended, fold new settings into the same transition.
        // Keep joins closed until the drive loop has the latest limits.
        guard !changingMode else { return }
        defer { if modeChanged { changingMode = false } }
        if modeChanged {
            changingMode = true
            await closeSessions()
        } else {
            broadcastStatus(force: false)
        }
        while true {
            let latest = self.config
            await driveLoop.setLimits(Self.driveLimits(config: latest, timings: timings, hasMedia: media != nil))
            if self.config == latest { return }
        }
    }

    public var driverID: ClientID? { roster.driverID }

    /// Joined clients in join order, including the local pad while it's a member.
    public func clients() -> [HubClient] {
        roster.members.compactMap { hubClient($0.id) }
    }

    /// The current `status` payload.
    public func currentStatus() -> StatusPayload {
        StatusPayload(
            robot: robotStatus,
            ipad: ipadStatus,
            session: SessionSummary(
                driverId: roster.driverID,
                clients: roster.remoteCount,
                mediaPeers: connections.values.count { $0.countsAsMediaPeer },
                congressMode: config.congressMode,
                audioEnabled: config.audioEnabled,
                requireVideo: Self.driveLimits(config: config, timings: timings, hasMedia: media != nil).requireVideo,
                driverVideoConnected: roster.driverID.flatMap { connections[$0]?.mediaState } == .connected
            ),
            ts: (Date().timeIntervalSince1970 * 1000).rounded()
        )
    }

    /// What the drive loop is sending to the robot right now.
    public func robotOutputs() async -> RobotOutputs {
        await driveLoop.outputs
    }

    // MARK: Local pad (the iPad's own debug controls, client "local-ipad")

    /// Makes the iPad's local pad the driver. Always allowed (ignores `allowTakeover`).
    public func localTakeControl() async {
        roster.joinLocal(id: .localPad, name: "Local operator", now: .now)
        if case .success(let change?) = roster.takeControl(.localPad, allowTakeover: true) {
            await applyDriverChange(change)
        } else {
            emitClients()
        }
    }

    /// Releases control (if the pad drives) and removes the pad from the client list.
    public func localReleaseControl() async {
        let change = roster.releaseControl(.localPad)
        roster.leave(.localPad, now: .now)
        if let change {
            await applyDriverChange(change)
        } else {
            emitClients()
        }
    }

    /// Drive input from the local pad. Like a browser, call it at ~20 Hz while held and once with
    /// zeros on release; the 400 ms watchdog applies.
    @discardableResult
    public func localDrive(throttle: Double, turn: Double) async -> DriveInputResult {
        guard roster.driverID == ClientID.localPad else { return .notDriver }
        let result = await driveLoop.drive(from: .localPad, throttle: throttle, turn: turn)
        eventSink.yield(.driveInput(DriveInput(from: .localPad, throttle: throttle, turn: turn, result: result)))
        return result
    }

    /// Pole from the local pad: repeat `.up`/`.down` every 200 ms while held, `.stop` on release.
    @discardableResult
    public func localPole(_ action: PoleAction) async -> DriveInputResult {
        guard roster.driverID == ClientID.localPad else { return .notDriver }
        return await driveLoop.pole(from: .localPad, action: action)
    }

    @discardableResult
    public func localKickstand(_ action: KickstandAction) async -> DriveInputResult {
        guard roster.driverID == ClientID.localPad else { return .notDriver }
        await kickstand(action)
        return .accepted
    }

    /// All-stop from the app (E-STOP button, app leaving `.active`). The driver keeps the role, but
    /// drive and pole moves are ignored until the driver sends a neutral drive (releases the
    /// controls). Every client gets `estop` with `by: "local-ipad"`.
    public func emergencyStop() async {
        await emergencyStop(by: nil)
    }

    // MARK: Serving clients

    private enum PendingMedia: Sendable {
        case offer(sdp: String, cameraOffer: UUID?)
        case stopMedia
        case ice(IceCandidate?)
    }

    /// Serves one client until its connection closes. Call from the connection's task.
    public nonisolated func serve(_ transport: any ClientTransport, secure: Bool) async {
        guard let id = await register(transport, secure: secure) else {
            transport.close(code: HubCloseCode.serverStopping, reason: "server not running")
            return
        }
        // offer/ice run on their own serial queue: the media engine can take a while to answer,
        // and this client's `stop` and `drive` mustn't wait behind it.
        let (mediaQueue, mediaSink) = AsyncStream.makeStream(of: PendingMedia.self)
        Task { [weak self] in
            for await message in mediaQueue {
                guard let self else { return }
                await self.handleMedia(message, from: id)
            }
        }
        for await text in transport.inbound {
            if let deferred = await handle(text, from: id) { mediaSink.yield(deferred) }
        }
        mediaSink.finish()
        await clientGone(id)
    }

    private func register(_ transport: any ClientTransport, secure: Bool) -> ClientID? {
        guard isRunning, !changingMode else { return nil }
        clientCounter += 1
        let suffix = String(UInt16.random(in: .min ... .max), radix: 16)
        let id = ClientID("c\(clientCounter)-\(suffix)")
        connections[id] = Connection(transport: transport, secure: secure, lastSeen: .now)
        return id
    }

    /// Handles one message. Returns `offer`/`ice` instead of handling them; the caller queues them
    /// for `handleMedia`.
    private func handle(_ text: String, from id: ClientID) async -> PendingMedia? {
        guard var connection = connections[id] else { return nil }
        connection.lastSeen = .now
        connections[id] = connection

        let message: ClientMessage
        do {
            message = try ClientMessage.decode(text)
        } catch {
            send(.error(code: .badMessage, message: "invalid message"), to: id)
            if !connection.joined { await disconnect(id, code: HubCloseCode.badMessage, reason: "invalid message") }
            return nil
        }

        guard connection.joined else {
            guard case .join(let join) = message else {
                send(.error(code: .badMessage, message: "the first message must be join"), to: id)
                await disconnect(id, code: HubCloseCode.badMessage, reason: "join first")
                return nil
            }
            await handleJoin(join, from: id)
            return nil
        }

        switch message {
        case .join:
            send(.error(code: .badMessage, message: "already joined"), to: id)
        case .ping(let t):
            send(.pong(t: t), to: id)
        case .drive(let throttle, let turn, let refreshOnly, let stopId, let motionId, let resumeFrom):
            guard checkDriver(id) else { return nil }
            // A neutral command queued before E-STOP must not re-arm a later reversal.
            if let pending = connections[id]?.pendingStopID {
                guard stopId == pending, resumeFrom == nil, !refreshOnly, throttle == 0, turn == 0 else {
                    eventSink.yield(.driveInput(DriveInput(from: id, throttle: throttle, turn: turn, result: .eStopped)))
                    return nil
                }
                // The robot can disconnect between the stop and its acknowledgement.
                connections[id]?.pendingStopID = nil
            } else if !checkRobot(id) { return nil }
            let receivedAt = ContinuousClock.now
            if let resumeFrom {
                // The first command can arrive after the deadline even on a timely reconnect.
                guard let prior = lastRotation, prior.client != id, prior.motion == resumeFrom,
                      receivedAt < prior.until, prior.turn * turn > 0, throttle == 0,
                      !refreshOnly, motionId != nil else {
                    reportExpiredMotion(motionId, to: id)
                    return nil
                }
            }
            let previousStop = stopID
            let result = await driveLoop.drive(from: id, throttle: throttle, turn: turn, refreshOnly: refreshOnly)
            if roster.driverID == id, previousStop == stopID {
                // A tagged pause and rejected repeats leave the original deadline intact,
                // including repeats queued before the iPad's peer reports connected.
                let taggedPause = throttle == 0 && turn == 0 && lastRotation?.matchesPause(from: id, motionId: motionId) == true
                let delayedRepeat = refreshOnly && throttle == 0 && turn != 0 && (result == .expired || result == .videoRequired)
                if result == .accepted, let motionId, throttle == 0, turn != 0,
                   robotStatus.connected, robotStatus.kickstand == .retracted {
                    lastRotation = Rotation(client: id, motion: motionId, turn: turn,
                                            until: receivedAt + timings.rotationResumeWindow)
                } else if resumeFrom != nil, result == .videoRequired, let motionId {
                    lastRotation?.attemptedRestart = (id, motionId)
                } else if !taggedPause && !delayedRepeat {
                    lastRotation = nil
                }
            }
            if result == .expired { reportExpiredMotion(motionId, to: id) }
            eventSink.yield(.driveInput(DriveInput(from: id, throttle: throttle, turn: turn, result: result)))
        case .pole(let action, let refreshOnly, let motionId):
            guard checkDriver(id), checkRobot(id) else { return nil }
            guard action == .stop || connections[id]?.pendingStopID == nil else { return nil }
            let result = await driveLoop.pole(from: id, action: action, refreshOnly: refreshOnly)
            if result == .expired { reportExpiredMotion(motionId, to: id) }
        case .kickstand(let action):
            guard checkDriver(id), checkRobot(id) else { return nil }
            await kickstand(action)
        case .displayText, .returnToText:
            guard config.congressMode else {
                send(.error(code: .badMessage, message: "Congress mode is off"), to: id)
                return nil
            }
            guard checkDriver(id) else { return nil }
            if case .displayText(let text) = message { connections[id]?.displayText = text }
            connections[id]?.camera = .off
            emitClients()
        case .stop:
            await emergencyStop(by: id)
        case .takeControl:
            switch roster.takeControl(id, allowTakeover: config.allowTakeover) {
            case .failure(let code):
                send(.error(code: code, message: "takeover is disabled while someone else drives"), to: id)
            case .success(let change?):
                await applyDriverChange(change)
            case .success(nil):
                break
            }
        case .releaseControl:
            if let change = roster.releaseControl(id) { await applyDriverChange(change) }
        case .offer(let sdp, let shareCamera):
            // Each opt-in replaces the previous one, even if the driver hasn't changed.
            let optedIn = config.congressMode && shareCamera && roster.driverID == id
            let token = optedIn ? UUID() : nil
            connections[id]?.camera = token.map(DriverCamera.pending) ?? .off
            if connection.camera == .sharing { emitClients() }
            return .offer(sdp: sdp, cameraOffer: token)
        case .ice(let candidate):
            return .ice(candidate)
        case .stopMedia:
            guard config.congressMode else { return nil }
            connections[id]?.camera = .off
            emitClients()
            return .stopMedia
        }
        return nil
    }

    /// `offer` and `ice`, in the client's order, on the client's media queue.
    private func handleMedia(_ message: PendingMedia, from id: ClientID) async {
        guard connections[id]?.joined == true else { return }
        switch message {
        case .offer(let sdp, let cameraOffer):
            await handleOffer(sdp, from: id, cameraOffer: cameraOffer)
        case .ice(let candidate):
            await media?.handleRemoteCandidate(client: id, candidate: candidate)
        case .stopMedia:
            connections[id]?.hasMedia = false
            connections[id]?.mediaState = nil
            await media?.clientDidLeave(id)
            emitClients()
            broadcastStatus(force: false)
        }
    }

    private func handleJoin(_ join: ClientMessage.Join, from id: ClientID) async {
        guard join.v == DoubleKitInfo.protocolVersion else {
            send(.error(code: .badMessage, message: "unsupported protocol version \(join.v)"), to: id)
            await disconnect(id, code: HubCloseCode.badMessage, reason: "unsupported version")
            return
        }
        guard let connection = connections[id] else { return }
        let result = roster.join(
            id: id, clientKey: join.clientKey, name: join.name, code: join.code, wantControl: join.wantControl,
            access: SessionRoster.Access(requireCode: config.requireCode, code: config.accessCode),
            remoteAddress: connection.transport.remoteAddress, now: .now
        )
        switch result {
        case .rejected(let code):
            let locked = roster.codeEntryLocked(now: .now)
            if locked && !lockoutLogged {
                eventSink.yield(.error("too many wrong access codes; every code attempt is refused for up to \(roster.codeFailureWindow)"))
            }
            lockoutLogged = locked
            send(.error(code: code, message: "wrong access code"), to: id)
            await disconnect(id, code: HubCloseCode.badCode, reason: "wrong access code")
        case .accepted(let role, let change, let replaced):
            connections[id]?.joined = true
            connections[id]?.ackStops = join.ackStops
            connections[id]?.name = join.name
            let old = replaced.flatMap { connections.removeValue(forKey: $0) }
            old?.transport.close(code: HubCloseCode.replaced, reason: "replaced by a newer connection")
            var greeting = welcome(for: id, role: role, secure: connection.secure)
            if change?.reason == .reclaimed, let lastRotation {
                let remaining = Int((lastRotation.until - .now).seconds * 1000)
                if remaining > 0 {
                    greeting.resumeRotation = .init(clientId: lastRotation.client, motionId: lastRotation.motion,
                                                    remainingMs: remaining)
                }
            }
            send(.welcome(greeting), to: id)
            if let change {
                await applyDriverChange(change, skipping: id)
            } else {
                emitClients()
                broadcastStatus(force: false)
            }
            if let replaced, old?.hasMedia == true { await media?.clientDidLeave(replaced) }
        }
    }

    private func welcome(for id: ClientID, role: Role, secure: Bool) -> ServerMessage.Welcome {
        ServerMessage.Welcome(
            clientId: id,
            role: role,
            iceServers: config.iceServers,
            secure: secure,
            limits: DriveLimitsInfo(
                driveHz: Int((1 / timings.driveInterval.seconds).rounded()),
                driveTimeoutMs: Int((timings.driveTimeout.seconds * 1000).rounded()),
                maxSpeed: config.maxSpeed,
                maxTurn: config.maxTurn
            ),
            server: ServerInfo(name: config.serverName),
            status: currentStatus()
        )
    }

    private func handleOffer(_ sdp: String, from id: ClientID, cameraOffer: UUID?) async {
        guard let media else {
            send(.error(code: .mediaUnavailable, message: "this server has no video"), to: id)
            return
        }
        let others = connections.count { $0.key != id && $0.value.countsAsMediaPeer }
        guard others < config.maxMediaPeers else {
            send(.error(code: .mediaFull, message: "too many video clients; control and status still work"), to: id)
            return
        }
        func canShare() -> Bool {
            guard let cameraOffer, roster.driverID == id else { return false }
            return connections[id]?.camera == .pending(cameraOffer)
        }
        connections[id]?.hasMedia = true
        do {
            let answer = try await media.handleOffer(client: id, sdp: sdp, shareCamera: canShare())
            guard connections[id] != nil else {
                // Left while the engine was answering; make sure its peer is gone.
                await media.clientDidLeave(id)
                return
            }
            if canShare() {
                connections[id]?.camera = .sharing
                emitClients()
            }
            send(.answer(sdp: answer), to: id)
        } catch {
            connections[id]?.hasMedia = false
            let (code, text): (ErrorCode, String) =
                switch error as? MediaError {
                case .full: (.mediaFull, "too many video clients; control and status still work")
                case .unavailable: (.mediaUnavailable, "video is unavailable")
                case .offerFailed(let reason): (.offerFailed, reason)
                case nil: (.offerFailed, "\(error)")
                }
            send(.error(code: code, message: text), to: id)
            eventSink.yield(.error("offer from \(id) failed: \(text)"))
        }
        broadcastStatus(force: false)
    }

    private func kickstand(_ action: KickstandAction) async {
        switch action {
        case .deploy:
            // Latched like E-STOP: the driver releases the controls before driving again.
            lastRotation = nil
            await driveLoop.eStop()
            await robot.deployKickstand()
        case .retract:
            await robot.retractKickstand()
        }
    }

    private func emergencyStop(by id: ClientID?) async {
        lastRotation = nil
        eventSink.yield(.emergencyStop(by: id))
        let by = id ?? .localPad
        let byName = roster.member(by)?.name ?? (by == .localPad ? "Local operator" : nil)
        stopID += 1
        let current = stopID
        if let driver = roster.driverID, connections[driver]?.ackStops == true {
            connections[driver]?.pendingStopID = current
        }
        await driveLoop.eStop()
        guard stopID == current else { return }
        let text = ServerMessage.estop(by: by, byName: byName, stopId: current).jsonText()
        for connection in connections.values where connection.joined {
            connection.transport.send(text)
        }
    }

    /// `true` if `id` drives; otherwise sends a (rate-limited) `not_driver`.
    private func checkDriver(_ id: ClientID) -> Bool {
        if roster.driverID == id { return true }
        sendRateLimited(.notDriver, "you are not the driver", to: id)
        return false
    }

    /// `true` if the robot is connected; otherwise sends a (rate-limited) `robot_disconnected`.
    private func checkRobot(_ id: ClientID) -> Bool {
        if robotStatus.connected { return true }
        sendRateLimited(.robotDisconnected, "the robot is not connected", to: id)
        return false
    }

    private func reportExpiredMotion(_ motionId: Int?, to id: ClientID) {
        if let motionId {
            send(.error(code: .motionExpired, message: "Motion timed out.", motionId: motionId), to: id)
        } else {
            sendRateLimited(.motionExpired, "Motion timed out.", to: id)
        }
    }

    private func sendRateLimited(_ code: ErrorCode, _ text: String, to id: ClientID) {
        let now = ContinuousClock.now
        if let last = connections[id]?.lastErrorAt[code], now - last < timings.errorRepeatInterval { return }
        connections[id]?.lastErrorAt[code] = now
        send(.error(code: code, message: text), to: id)
    }

    // MARK: Driver changes

    /// Tells everyone (except `skipping`, who got a `welcome`), then stops the robot and points the
    /// drive gate and the media presenter at the new driver.
    private func applyDriverChange(_ change: SessionRoster.DriverChange, skipping: ClientID? = nil) async {
        if change.reason != .left && change.reason != .reclaimed { lastRotation = nil }
        driverGeneration += 1
        let generation = driverGeneration
        if let previous = change.previous {
            connections[previous]?.pendingStopID = nil
            connections[previous]?.displayText = ""
            connections[previous]?.camera = .off
        }
        let driver = change.current
        let driverName = driver.flatMap { roster.member($0)?.name }
        for (id, connection) in connections where connection.joined && id != skipping {
            send(.role(ServerMessage.RoleUpdate(
                role: id == driver ? .driver : .viewer, driverId: driver, driverName: driverName, reason: change.reason
            )), to: id)
        }
        eventSink.yield(.driverChanged(driver: driver.flatMap { hubClient($0) }, reason: change.reason))
        emitClients()
        broadcastStatus(force: false)
        await syncDriveLoop()
        // A later handoff may have finished while the robot was stopping. Only the latest
        // change can revoke the previous camera and select the new presenter.
        guard generation == driverGeneration else { return }
        await media?.driverDidChange(driver)
    }

    /// Concurrent driver changes can reach the drive loop out of order. Repeat until it
    /// matches the roster, without replaying media callbacks.
    private func syncDriveLoop() async {
        while true {
            let driver = roster.driverID
            let mediaState = driver.flatMap { connections[$0]?.mediaState }
            await driveLoop.setDriver(driver, mediaState: mediaState, videoExempt: driver == ClientID.localPad)
            guard roster.driverID == driver else { continue }
            if let driver, let latest = connections[driver]?.mediaState, latest != mediaState {
                await driveLoop.updateMedia(latest, for: driver)
            }
            return
        }
    }

    // MARK: Leaving

    private func disconnect(_ id: ClientID, code: UInt16, reason: String) async {
        connections[id]?.transport.close(code: code, reason: reason)
        await clientGone(id)
    }

    private func clientGone(_ id: ClientID) async {
        guard let connection = connections.removeValue(forKey: id) else { return }
        connection.transport.close(code: WSCloseCode.normal, reason: "")
        if let change = roster.leave(id, now: .now) {
            await applyDriverChange(change)
        } else if connection.joined {
            emitClients()
            broadcastStatus(force: false)
        }
        if connection.hasMedia { await media?.clientDidLeave(id) }
    }

    // MARK: Media events

    private func startMediaConsumerIfNeeded() {
        guard mediaConsumer == nil, let media else { return }
        // The engine's stream has one consumer for its lifetime, so this task outlives stop().
        let events = media.events
        mediaConsumer = Task { [weak self] in
            for await event in events {
                guard let self else { return }
                await self.handleMediaEvent(event)
            }
        }
    }

    private func handleMediaEvent(_ event: MediaEvent) async {
        switch event {
        case .localCandidate(let client, let candidate):
            guard connections[client]?.joined == true else { return }
            send(.ice(candidate), to: client)
        case .peerState(let client, let state):
            guard connections[client] != nil else { return }
            connections[client]?.mediaState = state
            await driveLoop.updateMedia(state, for: client)
            emitClients()
            broadcastStatus(force: false)
        }
    }

    // MARK: Robot and status

    private func robotStatusChanged(_ status: RobotStatus) async {
        if !status.connected || status.kickstand != .retracted { lastRotation = nil }
        let wasConnected = robotStatus.connected
        robotStatus = status
        eventSink.yield(.robotStatus(status))
        broadcastStatus(force: false)
        if wasConnected && !status.connected { await driveLoop.allStop() }
    }

    private func periodic() async {
        let now = ContinuousClock.now
        let stale = connections.filter { now - $0.value.lastSeen > timings.livenessTimeout }.map(\.key)
        for id in stale where connections[id] != nil {
            await disconnect(id, code: HubCloseCode.timeout, reason: "no message for \(timings.livenessTimeout)")
        }
        ipadStatus = await ipadStatusProvider()
        guard isRunning else { return }
        broadcastStatus(force: true)
    }

    /// Sends `status` to every joined client: always with `force`, otherwise only if something
    /// other than the timestamp changed since the last broadcast.
    private func broadcastStatus(force: Bool) {
        let payload = currentStatus()
        if !force, var last = lastBroadcast {
            last.ts = payload.ts
            if last == payload { return }
        }
        lastBroadcast = payload
        let text = ServerMessage.status(payload).jsonText()
        for connection in connections.values where connection.joined {
            connection.transport.send(text)
        }
    }

    // MARK: Helpers

    private func send(_ message: ServerMessage, to id: ClientID) {
        connections[id]?.transport.send(message.jsonText())
    }

    private func hubClient(_ id: ClientID) -> HubClient? {
        guard let member = roster.member(id) else { return nil }
        let connection = connections[id]
        return HubClient(
            id: id,
            name: member.name,
            role: roster.driverID == id ? .driver : .viewer,
            secure: connection?.secure ?? member.isLocal,
            isLocal: member.isLocal,
            remoteAddress: connection?.transport.remoteAddress,
            mediaState: connection?.mediaState,
            displayText: connection?.displayText ?? "",
            sharesCamera: roster.driverID == id && connection?.camera == .sharing
        )
    }

    private func emitClients() {
        eventSink.yield(.clientsChanged(clients()))
    }

    private static func driveLimits(config: HubConfig, timings: HubTimings, hasMedia: Bool) -> DriveLimits {
        DriveLimits(
            maxSpeed: config.maxSpeed,
            maxTurn: config.maxTurn,
            acceleration: timings.acceleration,
            driveTimeout: timings.driveTimeout,
            poleTimeout: timings.poleTimeout,
            requireVideo: config.requireVideoForDriving && hasMedia && !config.congressMode
        )
    }
}
