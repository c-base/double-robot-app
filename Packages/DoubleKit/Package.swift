// swift-tools-version: 6.0
import PackageDescription

// Module layout (one owner per module so agents can work in parallel):
//   DoubleProtocol  pure-Swift robot wire codec, no dependencies
//   DoubleRobot     RobotController contract + SimulatedRobot + ExternalAccessoryRobot
//   DoubleKit       web server, sessions, drive safety, media signaling contract;
//                   re-exports DoubleRobot so the app only imports DoubleKit
//   DoubleDevServer `swift run double-dev-server` on the Mac
let package = Package(
    name: "DoubleKit",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [
        .library(name: "DoubleKit", targets: ["DoubleKit"]),
        .executable(name: "double-dev-server", targets: ["DoubleDevServer"]),
    ],
    targets: [
        .target(name: "DoubleProtocol"),
        .target(
            name: "DoubleRobot",
            dependencies: ["DoubleProtocol"],
            linkerSettings: [.linkedFramework("ExternalAccessory", .when(platforms: [.iOS]))]
        ),
        .target(name: "DoubleKit", dependencies: ["DoubleRobot"]),
        .executableTarget(name: "DoubleDevServer", dependencies: ["DoubleKit"]),
        .testTarget(name: "DoubleProtocolTests", dependencies: ["DoubleProtocol"]),
        .testTarget(name: "DoubleRobotTests", dependencies: ["DoubleRobot"]),
        .testTarget(name: "DoubleKitTests", dependencies: ["DoubleKit"]),
    ],
    swiftLanguageModes: [.v6]
)
