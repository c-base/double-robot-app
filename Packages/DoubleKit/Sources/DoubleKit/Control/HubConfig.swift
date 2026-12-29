/// Runtime settings for `SessionHub`. Change them with `SessionHub.updateConfig(_:)`.
public struct HubConfig: Sendable, Equatable {
    /// Output throttle at full input, 0...1.
    public var maxSpeed: Double
    /// Output turn at full input, 0...1.
    public var maxTurn: Double
    /// A viewer's `takeControl` demotes the current driver. When off, it gets `takeover_disabled`
    /// (unless nobody drives). The iPad's local pad can always take control.
    public var allowTakeover: Bool
    /// `join` must carry `accessCode`.
    public var requireCode: Bool
    public var accessCode: String
    /// Ignore `drive` unless the driver's peer connection is connected. Only applies when the
    /// hub has a `MediaSignaling` (never on the dev server) and never to the local pad.
    public var requireVideoForDriving: Bool
    public var congressMode: Bool
    public var congressAudio: Bool
    public var audioEnabled: Bool { !congressMode || congressAudio }
    /// Sent to browsers in `welcome.iceServers`.
    public var iceServers: [IceServer]
    /// Clients with media beyond this get `error media_full` before the engine is asked.
    public var maxMediaPeers: Int
    /// `welcome.server.name`.
    public var serverName: String

    public init(
        maxSpeed: Double = 0.6,
        maxTurn: Double = 0.7,
        allowTakeover: Bool = true,
        requireCode: Bool = true,
        accessCode: String = HubConfig.randomAccessCode(),
        requireVideoForDriving: Bool = true,
        congressMode: Bool = false,
        congressAudio: Bool = false,
        iceServers: [IceServer] = [],
        maxMediaPeers: Int = 3,
        serverName: String = DoubleKitInfo.serverName
    ) {
        self.maxSpeed = maxSpeed
        self.maxTurn = maxTurn
        self.allowTakeover = allowTakeover
        self.requireCode = requireCode
        self.accessCode = accessCode
        self.requireVideoForDriving = requireVideoForDriving
        self.congressMode = congressMode
        self.congressAudio = congressAudio
        self.iceServers = iceServers
        self.maxMediaPeers = maxMediaPeers
        self.serverName = serverName
    }

    /// A random 4-digit code, e.g. "0427".
    public static func randomAccessCode() -> String {
        let n = Int.random(in: 0..<10_000)
        let digits = String(n)
        return String(repeating: "0", count: 4 - digits.count) + digits
    }
}

/// Timeouts and rates. The defaults are the protocol's; tests shorten them.
public struct HubTimings: Sendable, Equatable {
    /// Close a client after this long without any message (also: join deadline).
    public var livenessTimeout: Duration
    /// Status fan-out period (2 Hz).
    public var statusInterval: Duration
    /// How long a dropped driver's `clientKey` can reclaim the role.
    public var reclaimGrace: Duration
    /// Maximum age of the last accepted automatic turn on driver reclaim.
    public var rotationResumeWindow: Duration
    public var driveInterval: Duration
    public var driveTimeout: Duration
    public var poleTimeout: Duration
    public var acceleration: Double
    /// Minimum gap between repeated `not_driver` / `robot_disconnected` errors to one client.
    public var errorRepeatInterval: Duration

    public init(
        livenessTimeout: Duration = .seconds(5),
        statusInterval: Duration = .milliseconds(500),
        reclaimGrace: Duration = .seconds(15),
        rotationResumeWindow: Duration = .seconds(5),
        driveInterval: Duration = .milliseconds(50),
        driveTimeout: Duration = .milliseconds(400),
        poleTimeout: Duration = .milliseconds(600),
        acceleration: Double = 3.0,
        errorRepeatInterval: Duration = .seconds(1)
    ) {
        self.livenessTimeout = livenessTimeout
        self.statusInterval = statusInterval
        self.reclaimGrace = reclaimGrace
        self.rotationResumeWindow = rotationResumeWindow
        self.driveInterval = driveInterval
        self.driveTimeout = driveTimeout
        self.poleTimeout = poleTimeout
        self.acceleration = acceleration
        self.errorRepeatInterval = errorRepeatInterval
    }
}

/// WebSocket close codes the hub uses (4000–4999 are application codes).
public enum HubCloseCode {
    /// Wrong access code (after `error bad_code`). Browsers shouldn't auto-reconnect.
    public static let badCode: UInt16 = 4001
    /// First message wasn't a valid `join` (after `error bad_message`).
    public static let badMessage: UInt16 = 4002
    /// A newer connection with the same `clientKey` replaced this one.
    public static let replaced: UInt16 = 4003
    /// No message for `livenessTimeout`.
    public static let timeout: UInt16 = 4004
    /// The server is stopping (app left the foreground).
    public static let serverStopping: UInt16 = WSCloseCode.goingAway
}

/// A client as shown in the app UI.
public struct HubClient: Sendable, Equatable, Identifiable {
    public var id: ClientID
    public var name: String?
    public var role: Role
    /// Connected through the HTTPS listener.
    public var secure: Bool
    /// The iPad's own debug pad.
    public var isLocal: Bool
    public var remoteAddress: String?
    public var mediaState: MediaPeerState?
    public var displayText: String
    /// The current Congress driver has opted into showing video for this turn.
    public var sharesCamera: Bool
}

public struct DriveInput: Sendable, Equatable {
    public var from: ClientID
    public var throttle: Double
    public var turn: Double
    public var result: DriveInputResult
}

/// Events for the app UI. `SessionHub.events` has one consumer; old events are dropped if it
/// falls behind.
public enum HubEvent: Sendable, Equatable {
    /// The client list changed (join, leave, role or media state change).
    case clientsChanged([HubClient])
    /// `driver` is `nil` when nobody drives.
    case driverChanged(driver: HubClient?, reason: RoleReason)
    /// Raw driver input (before scaling), at up to 20 Hz.
    case driveInput(DriveInput)
    /// Someone sent `stop` (`nil` = the app's `emergencyStop()`).
    case emergencyStop(by: ClientID?)
    case robotStatus(RobotStatus)
    /// Something worth logging, e.g. an offer that failed.
    case error(String)
}

extension ClientID {
    /// The iPad's own debug pad, acting as a client through `SessionHub.local*`.
    public static let localPad = ClientID("local-ipad")
}
