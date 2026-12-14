import DoubleKit

/// Builds the robot for a `RobotSource` setting.
@MainActor
enum RobotFactory {
    enum Kind: Sendable, Equatable {
        case simulated, accessory
    }

    static func resolve(_ source: RobotSource) -> Kind {
        switch source {
        case .simulated: return .simulated
        case .accessory: return .accessory
        case .auto:
            #if targetEnvironment(simulator)
            return .simulated
            #else
            return .accessory
            #endif
        }
    }

    static func make(_ source: RobotSource) -> any RobotController {
        switch resolve(source) {
        case .simulated:
            return SimulatedRobot()
        case .accessory:
            #if canImport(ExternalAccessory)
            return ExternalAccessoryRobot()
            #else
            return SimulatedRobot()
            #endif
        }
    }
}
