#if os(iOS) && canImport(ExternalAccessory)
import ExternalAccessory
import DoubleProtocol

// Placeholder so the contract is exercised on iOS builds. TODO(robot agent): EASession transport
// on the main run loop using DoubleProtocol (see docs/research/double-protocol.md).

/// The real robot over External Accessory (`com.doublerobotics.pancho`).
/// `@MainActor` because EA streams are scheduled on the main run loop and
/// `EAAccessoryManager` notifications arrive on main.
@MainActor
public final class ExternalAccessoryRobot: RobotController {
    public static let protocolString = "com.doublerobotics.pancho"

    public private(set) var status = RobotStatus.disconnected

    private var subscribers: [Int: AsyncStream<RobotStatus>.Continuation] = [:]
    private var nextSubscriberID = 0

    public init() {}

    public func start() async {}
    public func shutdown() async {}
    public func drive(throttle: Double, turn: Double) async {}
    public func pole(_ action: PoleAction) async {}
    public func deployKickstand() async {}
    public func retractKickstand() async {}
    public func stop() async {}
    public func requestStatus() async {}

    public func statusUpdates() async -> AsyncStream<RobotStatus> {
        let (stream, continuation) = AsyncStream.makeStream(of: RobotStatus.self, bufferingPolicy: .bufferingNewest(1))
        let id = nextSubscriberID
        nextSubscriberID += 1
        subscribers[id] = continuation
        continuation.onTermination = { [weak self] _ in
            Task { @MainActor in self?.subscribers[id] = nil }
        }
        continuation.yield(status)
        return stream
    }
}
#endif
