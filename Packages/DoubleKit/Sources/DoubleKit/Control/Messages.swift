import Foundation

// The v1 JSON control protocol (docs/research/architecture-plan.md, "JSON message schema (v1)").
// Every message is a flat JSON object with a "type" field.

/// A message from a browser (or test client).
public enum ClientMessage: Sendable, Equatable, Decodable {
    case join(Join)
    case offer(sdp: String, shareCamera: Bool = false)
    case stopMedia
    /// `nil` = end of candidates.
    case ice(IceCandidate?)
    /// `throttle` and `turn` in -1...1 (clamped on decode); forward and right are positive.
    case drive(throttle: Double, turn: Double, refreshOnly: Bool = false, stopId: Int? = nil,
               motionId: Int? = nil, resumeFrom: Int? = nil)
    case pole(PoleAction, refreshOnly: Bool = false, motionId: Int? = nil)
    case kickstand(KickstandAction)
    case displayText(String)
    case returnToText
    case stop
    case takeControl
    case releaseControl
    case ping(t: Double)

    public struct Join: Sendable, Equatable {
        public var v: Int
        public var clientKey: String
        public var name: String?
        public var code: String?
        public var wantControl: Bool
        public var ackStops: Bool

        public init(
            v: Int = 1, clientKey: String, name: String? = nil, code: String? = nil,
            wantControl: Bool, ackStops: Bool = false
        ) {
            self.v = v
            self.clientKey = clientKey
            self.name = name
            self.code = code
            self.wantControl = wantControl
            self.ackStops = ackStops
        }
    }

    private enum CodingKeys: String, CodingKey {
        case type, v, clientKey, name, code, wantControl, sdp, shareCamera, candidate,
            throttle, turn, action, t, text, refreshOnly, ackStops, stopId, motionId, resumeFrom
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let type = try c.decode(String.self, forKey: .type)
        switch type {
        case "join":
            let clientKey = try c.decode(String.self, forKey: .clientKey)
            guard !clientKey.isEmpty, clientKey.count <= 128 else {
                throw DecodingError.dataCorruptedError(forKey: .clientKey, in: c, debugDescription: "clientKey must be 1...128 characters")
            }
            self = .join(Join(
                v: try c.decode(Int.self, forKey: .v),
                clientKey: clientKey,
                name: try c.decodeIfPresent(String.self, forKey: .name).map { String($0.prefix(64)) },
                code: try c.decodeIfPresent(String.self, forKey: .code),
                wantControl: try c.decodeIfPresent(Bool.self, forKey: .wantControl) ?? false,
                ackStops: try c.decodeIfPresent(Bool.self, forKey: .ackStops) ?? false
            ))
        case "offer":
            self = .offer(
                sdp: try c.decode(String.self, forKey: .sdp),
                shareCamera: try c.decodeIfPresent(Bool.self, forKey: .shareCamera) ?? false
            )
        case "stopMedia":
            self = .stopMedia
        case "ice":
            self = .ice(try c.decodeIfPresent(IceCandidate.self, forKey: .candidate))
        case "drive":
            let throttle = try c.decode(Double.self, forKey: .throttle)
            let turn = try c.decode(Double.self, forKey: .turn)
            guard throttle.isFinite, turn.isFinite else {
                throw DecodingError.dataCorruptedError(forKey: .throttle, in: c, debugDescription: "not finite")
            }
            self = .drive(
                throttle: throttle.clamped(to: -1...1), turn: turn.clamped(to: -1...1),
                refreshOnly: try c.decodeIfPresent(Bool.self, forKey: .refreshOnly) ?? false,
                stopId: try c.decodeIfPresent(Int.self, forKey: .stopId),
                motionId: try c.decodeIfPresent(Int.self, forKey: .motionId),
                resumeFrom: try c.decodeIfPresent(Int.self, forKey: .resumeFrom)
            )
        case "pole":
            self = .pole(
                try c.decode(PoleAction.self, forKey: .action),
                refreshOnly: try c.decodeIfPresent(Bool.self, forKey: .refreshOnly) ?? false,
                motionId: try c.decodeIfPresent(Int.self, forKey: .motionId)
            )
        case "kickstand":
            self = .kickstand(try c.decode(KickstandAction.self, forKey: .action))
        case "displayText":
            let text = try c.decode(String.self, forKey: .text)
            guard text.utf16.count <= 100 else {
                throw DecodingError.dataCorruptedError(forKey: .text, in: c, debugDescription: "message too long")
            }
            self = .displayText(text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " "))
        case "returnToText":
            self = .returnToText
        case "stop":
            self = .stop
        case "takeControl":
            self = .takeControl
        case "releaseControl":
            self = .releaseControl
        case "ping":
            self = .ping(t: try c.decode(Double.self, forKey: .t))
        default:
            throw DecodingError.dataCorruptedError(forKey: .type, in: c, debugDescription: "unknown type \(type)")
        }
    }

    /// Decodes one message from WebSocket text.
    public static func decode(_ text: String) throws -> ClientMessage {
        try JSONDecoder().decode(ClientMessage.self, from: Data(text.utf8))
    }
}

public enum KickstandAction: String, Sendable, Codable, CaseIterable {
    /// Lower the kickstands ("Park").
    case deploy
    /// Raise the kickstands ("Stand").
    case retract
}

public enum Role: String, Sendable, Codable, CaseIterable {
    case driver, viewer
}

public enum RoleReason: String, Sendable, Codable, CaseIterable {
    case joined, takeover, released, reclaimed, left
}

public enum ErrorCode: String, Sendable, Codable, CaseIterable, Error {
    case badCode = "bad_code"
    case badMessage = "bad_message"
    case notDriver = "not_driver"
    case mediaFull = "media_full"
    case mediaUnavailable = "media_unavailable"
    case motionExpired = "motion_expired"
    case robotDisconnected = "robot_disconnected"
    case takeoverDisabled = "takeover_disabled"
    case offerFailed = "offer_failed"
}

/// One entry of `welcome.iceServers`, shaped like the browser's `RTCIceServer`.
public struct IceServer: Sendable, Equatable, Codable {
    public var urls: [String]
    public var username: String?
    public var credential: String?

    public init(urls: [String], username: String? = nil, credential: String? = nil) {
        self.urls = urls
        self.username = username
        self.credential = credential
    }

    public init(url: String) { self.init(urls: [url]) }

    private enum CodingKeys: String, CodingKey { case urls, username, credential }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        if let single = try? c.decode(String.self, forKey: .urls) {
            urls = [single]
        } else {
            urls = try c.decode([String].self, forKey: .urls)
        }
        username = try c.decodeIfPresent(String.self, forKey: .username)
        credential = try c.decodeIfPresent(String.self, forKey: .credential)
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(urls, forKey: .urls)
        try c.encodeIfPresent(username, forKey: .username)
        try c.encodeIfPresent(credential, forKey: .credential)
    }
}

/// The iPad's own state for `status.ipad`. The app fills it from `UIDevice`/`ProcessInfo`.
public struct IPadStatus: Sendable, Equatable, Codable {
    public enum Thermal: String, Sendable, Codable, CaseIterable {
        case nominal, fair, serious, critical
    }

    /// 0...1, or `nil` when unknown (simulator, battery monitoring off). Encodes as `null`.
    public var battery: Double?
    public var charging: Bool
    public var thermal: Thermal

    public init(battery: Double? = nil, charging: Bool = false, thermal: Thermal = .nominal) {
        self.battery = battery
        self.charging = charging
        self.thermal = thermal
    }

    public init(thermalState: ProcessInfo.ThermalState, battery: Double? = nil, charging: Bool = false) {
        let thermal: Thermal =
            switch thermalState {
            case .nominal: .nominal
            case .fair: .fair
            case .serious: .serious
            case .critical: .critical
            @unknown default: .nominal
            }
        self.init(battery: battery, charging: charging, thermal: thermal)
    }

    private enum CodingKeys: String, CodingKey { case battery, charging, thermal }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(battery, forKey: .battery)
        try c.encode(charging, forKey: .charging)
        try c.encode(thermal, forKey: .thermal)
    }
}

/// `status.session`.
public struct SessionSummary: Sendable, Equatable, Codable {
    public var driverId: ClientID?
    public var clients: Int
    public var mediaPeers: Int
    public var congressMode: Bool
    public var audioEnabled: Bool
    public var requireVideo: Bool
    public var driverVideoConnected: Bool

    public init(
        driverId: ClientID? = nil, clients: Int = 0, mediaPeers: Int = 0,
        congressMode: Bool = false, audioEnabled: Bool = true, requireVideo: Bool = false,
        driverVideoConnected: Bool = false
    ) {
        self.driverId = driverId
        self.clients = clients
        self.mediaPeers = mediaPeers
        self.congressMode = congressMode
        self.audioEnabled = audioEnabled
        self.requireVideo = requireVideo
        self.driverVideoConnected = driverVideoConnected
    }

    private enum CodingKeys: String, CodingKey {
        case driverId, clients, mediaPeers, congressMode, audioEnabled, requireVideo, driverVideoConnected
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(driverId, forKey: .driverId)
        try c.encode(clients, forKey: .clients)
        try c.encode(mediaPeers, forKey: .mediaPeers)
        try c.encode(congressMode, forKey: .congressMode)
        try c.encode(audioEnabled, forKey: .audioEnabled)
        try c.encode(requireVideo, forKey: .requireVideo)
        try c.encode(driverVideoConnected, forKey: .driverVideoConnected)
    }
}

/// The `status` payload (also embedded as `welcome.status`, without `type`).
public struct StatusPayload: Sendable, Equatable, Codable {
    public var robot: RobotStatus
    public var ipad: IPadStatus
    public var session: SessionSummary
    /// Milliseconds since 1970.
    public var ts: Double

    public init(robot: RobotStatus, ipad: IPadStatus, session: SessionSummary, ts: Double) {
        self.robot = robot
        self.ipad = ipad
        self.session = session
        self.ts = ts
    }
}

public struct DriveLimitsInfo: Sendable, Equatable, Codable {
    public var driveHz: Int
    public var driveTimeoutMs: Int
    public var maxSpeed: Double
    public var maxTurn: Double

    public init(driveHz: Int = 20, driveTimeoutMs: Int = 400, maxSpeed: Double, maxTurn: Double) {
        self.driveHz = driveHz
        self.driveTimeoutMs = driveTimeoutMs
        self.maxSpeed = maxSpeed
        self.maxTurn = maxTurn
    }
}

public struct ServerInfo: Sendable, Equatable, Codable {
    public var name: String
    public var version: String

    public init(name: String = DoubleKitInfo.serverName, version: String = DoubleKitInfo.version) {
        self.name = name
        self.version = version
    }
}

/// A message to a client.
public enum ServerMessage: Sendable, Equatable, Encodable {
    case welcome(Welcome)
    case answer(sdp: String)
    case ice(IceCandidate?)
    case role(RoleUpdate)
    case status(StatusPayload)
    case pong(t: Double)
    case error(code: ErrorCode, message: String, motionId: Int? = nil)
    /// Someone pressed E-STOP (`by` is a client id or `local-ipad`). Sent to every joined client.
    /// The robot stays stopped until the driver sends a neutral drive.
    case estop(by: ClientID, byName: String?, stopId: Int)

    public struct RotationResume: Sendable, Equatable, Encodable {
        public let clientId: ClientID
        public let motionId: Int
        public let remainingMs: Int
    }

    public struct Welcome: Sendable, Equatable {
        public var v: Int
        public var clientId: ClientID
        public var role: Role
        public var iceServers: [IceServer]
        public var secure: Bool
        public var limits: DriveLimitsInfo
        public var server: ServerInfo
        public var status: StatusPayload
        public var resumeRotation: RotationResume?

        public init(
            v: Int = DoubleKitInfo.protocolVersion, clientId: ClientID, role: Role, iceServers: [IceServer],
            secure: Bool, limits: DriveLimitsInfo, server: ServerInfo = ServerInfo(), status: StatusPayload
        ) {
            self.v = v
            self.clientId = clientId
            self.role = role
            self.iceServers = iceServers
            self.secure = secure
            self.limits = limits
            self.server = server
            self.status = status
        }
    }

    public struct RoleUpdate: Sendable, Equatable {
        /// The recipient's role.
        public var role: Role
        public var driverId: ClientID?
        public var driverName: String?
        public var reason: RoleReason

        public init(role: Role, driverId: ClientID?, driverName: String? = nil, reason: RoleReason) {
            self.role = role
            self.driverId = driverId
            self.driverName = driverName
            self.reason = reason
        }
    }

    private enum CodingKeys: String, CodingKey {
        case type, v, clientId, role, iceServers, secure, limits, server, status, sdp, candidate, driverId,
            driverName, reason, robot, ipad, session, ts, t, code, message, by, byName, stopId, motionId, resumeRotation
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .welcome(let w):
            try c.encode("welcome", forKey: .type)
            try c.encode(w.v, forKey: .v)
            try c.encode(w.clientId, forKey: .clientId)
            try c.encode(w.role, forKey: .role)
            try c.encode(w.iceServers, forKey: .iceServers)
            try c.encode(w.secure, forKey: .secure)
            try c.encode(w.limits, forKey: .limits)
            try c.encode(w.server, forKey: .server)
            try c.encode(w.status, forKey: .status)
            try c.encodeIfPresent(w.resumeRotation, forKey: .resumeRotation)
        case .answer(let sdp):
            try c.encode("answer", forKey: .type)
            try c.encode(sdp, forKey: .sdp)
        case .ice(let candidate):
            try c.encode("ice", forKey: .type)
            try c.encode(candidate, forKey: .candidate)
        case .role(let r):
            try c.encode("role", forKey: .type)
            try c.encode(r.role, forKey: .role)
            try c.encode(r.driverId, forKey: .driverId)
            try c.encodeIfPresent(r.driverName, forKey: .driverName)
            try c.encode(r.reason, forKey: .reason)
        case .status(let s):
            try c.encode("status", forKey: .type)
            try c.encode(s.robot, forKey: .robot)
            try c.encode(s.ipad, forKey: .ipad)
            try c.encode(s.session, forKey: .session)
            try c.encode(s.ts, forKey: .ts)
        case .pong(let t):
            try c.encode("pong", forKey: .type)
            try c.encode(t, forKey: .t)
        case .error(let code, let message, let motionId):
            try c.encodeIfPresent(motionId, forKey: .motionId)
            try c.encode("error", forKey: .type)
            try c.encode(code, forKey: .code)
            try c.encode(message, forKey: .message)
        case .estop(let by, let byName, let stopId):
            try c.encode(stopId, forKey: .stopId)
            try c.encode("estop", forKey: .type)
            try c.encode(by, forKey: .by)
            try c.encodeIfPresent(byName, forKey: .byName)
        }
    }

    /// JSON text for a WebSocket text frame.
    public func jsonText() -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        // Encoding these value types can't fail (all numbers are finite by construction).
        guard let data = try? encoder.encode(self) else { return #"{"type":"error","code":"bad_message","message":"encode"}"# }
        return String(decoding: data, as: UTF8.self)
    }
}

extension Comparable {
    func clamped(to range: ClosedRange<Self>) -> Self { min(max(self, range.lowerBound), range.upperBound) }
}
