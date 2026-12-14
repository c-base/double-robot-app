// Minimal stub so the app and dev server have a robot. TODO(robot agent): integrate pose,
// move the pole at a rate, 1.5 s kickstand transitions, slow battery drain, 5 Hz status,
// 500 ms drive watchdog.

public actor SimulatedRobot: RobotController {
    public private(set) var status: RobotStatus
    /// Last drive target, for tests and the debug UI.
    public private(set) var driveTarget: (throttle: Double, turn: Double) = (0, 0)
    public private(set) var poleAction: PoleAction = .stop

    private var subscribers: [Int: AsyncStream<RobotStatus>.Continuation] = [:]
    private var nextSubscriberID = 0

    public init() {
        status = RobotStatus(
            connected: false,
            battery: 0.8,
            kickstand: .deployed,
            poleHeight: 0,
            firmware: "sim",
            serial: "SIM-0000",
            hardwareVersion: "sim"
        )
    }

    deinit {
        for continuation in subscribers.values { continuation.finish() }
    }

    public func start() async {
        update { $0.connected = true }
    }

    public func shutdown() async {
        await stop()
        update { $0.connected = false }
    }

    public func drive(throttle: Double, turn: Double) async {
        driveTarget = (clamp(throttle), clamp(turn))
    }

    public func pole(_ action: PoleAction) async {
        poleAction = action
    }

    public func deployKickstand() async {
        driveTarget = (0, 0)
        update { $0.kickstand = .deployed }
    }

    public func retractKickstand() async {
        update { $0.kickstand = .retracted }
    }

    public func stop() async {
        driveTarget = (0, 0)
        poleAction = .stop
    }

    public func requestStatus() async {
        publish()
    }

    public func statusUpdates() async -> AsyncStream<RobotStatus> {
        let (stream, continuation) = AsyncStream.makeStream(of: RobotStatus.self, bufferingPolicy: .bufferingNewest(1))
        let id = nextSubscriberID
        nextSubscriberID += 1
        subscribers[id] = continuation
        continuation.onTermination = { [weak self] _ in
            Task { await self?.removeSubscriber(id) }
        }
        continuation.yield(status)
        return stream
    }

    private func removeSubscriber(_ id: Int) {
        subscribers[id] = nil
    }

    private func update(_ change: (inout RobotStatus) -> Void) {
        var next = status
        change(&next)
        guard next != status else { return }
        status = next
        publish()
    }

    private func publish() {
        for continuation in subscribers.values { continuation.yield(status) }
    }

    private func clamp(_ v: Double) -> Double {
        v.isNaN ? 0 : min(max(v, -1), 1)
    }
}
