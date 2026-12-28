import DoubleKit
import Foundation
import Observation

/// How the screen UI is oriented.
enum DisplayOrientation: String, CaseIterable, Identifiable, Sendable {
    /// The iPad sits upside down in the robot (camera at the bottom): the UI is shown
    /// `portraitUpsideDown` and the camera image is tagged for an upside-down device.
    case docked
    /// Follow the system (iPad held by hand or on a stand).
    case auto

    var id: String { rawValue }
    var label: String { self == .docked ? "Docked (upside down)" : "Auto" }
}

/// Which `RobotController` to use.
enum RobotSource: String, CaseIterable, Identifiable, Sendable {
    /// `SimulatedRobot` in the simulator, `ExternalAccessoryRobot` on a device.
    case auto
    case simulated
    case accessory

    var id: String { rawValue }
    var label: String {
        switch self {
        case .auto: "Auto"
        case .simulated: "Simulated"
        case .accessory: "Robot (Bluetooth)"
        }
    }
}

/// User settings, persisted in `UserDefaults`. Launch arguments override any key for one run
/// (`-displayOrientation auto`, `-cameraRotationTrim 90`, …) through the argument domain.
@MainActor
@Observable
final class AppSettings {
    @ObservationIgnored private let defaults: UserDefaults

    var displayOrientation: DisplayOrientation {
        didSet { defaults.set(displayOrientation.rawValue, forKey: Key.displayOrientation) }
    }
    /// Extra clockwise rotation of the outgoing camera image: 0, 90, 180 or 270. Fixes models
    /// whose camera sensor is mounted differently.
    var cameraRotationTrim: Int {
        didSet { defaults.set(cameraRotationTrim, forKey: Key.cameraRotationTrim) }
    }
    var maxSpeed: Double {
        didSet { defaults.set(maxSpeed, forKey: Key.maxSpeed) }
    }
    var maxTurn: Double {
        didSet { defaults.set(maxTurn, forKey: Key.maxTurn) }
    }
    var requireCode: Bool {
        didSet { defaults.set(requireCode, forKey: Key.requireCode) }
    }
    var accessCode: String {
        didSet { defaults.set(accessCode, forKey: Key.accessCode) }
    }
    var allowTakeover: Bool {
        didSet { defaults.set(allowTakeover, forKey: Key.allowTakeover) }
    }
    var congressMode: Bool {
        didSet { defaults.set(congressMode, forKey: Key.congressMode) }
    }
    var congressAudio: Bool {
        didSet { defaults.set(congressAudio, forKey: Key.congressAudio) }
    }
    var requireVideoForDriving: Bool {
        didSet { defaults.set(requireVideoForDriving, forKey: Key.requireVideoForDriving) }
    }
    /// Optional `stun:host:port`; empty = none (host candidates are enough on a LAN).
    var stunURL: String {
        didSet { defaults.set(stunURL, forKey: Key.stunURL) }
    }
    var robotSource: RobotSource {
        didSet { defaults.set(robotSource.rawValue, forKey: Key.robotSource) }
    }
    var showDebugPad: Bool {
        didSet { defaults.set(showDebugPad, forKey: Key.showDebugPad) }
    }
    var mirrorSelfPreview: Bool {
        didSet { defaults.set(mirrorSelfPreview, forKey: Key.mirrorSelfPreview) }
    }
    var showSelfPreview: Bool {
        didSet { defaults.set(showSelfPreview, forKey: Key.showSelfPreview) }
    }
    /// Power to the robot's head, i.e. its USB port that charges the iPad (SDK `headPowerOn`).
    var robotHeadPower: Bool {
        didSet { defaults.set(robotHeadPower, forKey: Key.robotHeadPower) }
    }
    /// Remote video fills the screen (cropping) instead of fitting (letterboxing).
    var videoFill: Bool {
        didSet { defaults.set(videoFill, forKey: Key.videoFill) }
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        defaults.register(defaults: [
            Key.displayOrientation: DisplayOrientation.docked.rawValue,
            Key.cameraRotationTrim: 0,
            Key.maxSpeed: 0.6,
            Key.maxTurn: 0.7,
            Key.requireCode: true,
            Key.allowTakeover: true,
            Key.requireVideoForDriving: true,
            Key.stunURL: "",
            Key.robotSource: RobotSource.auto.rawValue,
            Key.showDebugPad: false,
            Key.mirrorSelfPreview: true,
            Key.showSelfPreview: true,
            Key.videoFill: true,
            Key.robotHeadPower: true,
        ])
        displayOrientation = DisplayOrientation(rawValue: defaults.string(forKey: Key.displayOrientation) ?? "") ?? .docked
        cameraRotationTrim = Self.normalizedTrim(defaults.integer(forKey: Key.cameraRotationTrim))
        maxSpeed = defaults.double(forKey: Key.maxSpeed).clamped(to: 0.1...1)
        maxTurn = defaults.double(forKey: Key.maxTurn).clamped(to: 0.1...1)
        requireCode = defaults.bool(forKey: Key.requireCode)
        allowTakeover = defaults.bool(forKey: Key.allowTakeover)
        congressMode = defaults.bool(forKey: Key.congressMode)
        congressAudio = defaults.bool(forKey: Key.congressAudio)
        requireVideoForDriving = defaults.bool(forKey: Key.requireVideoForDriving)
        stunURL = defaults.string(forKey: Key.stunURL) ?? ""
        robotSource = RobotSource(rawValue: defaults.string(forKey: Key.robotSource) ?? "") ?? .auto
        showDebugPad = defaults.bool(forKey: Key.showDebugPad)
        mirrorSelfPreview = defaults.bool(forKey: Key.mirrorSelfPreview)
        showSelfPreview = defaults.bool(forKey: Key.showSelfPreview)
        videoFill = defaults.bool(forKey: Key.videoFill)
        robotHeadPower = defaults.bool(forKey: Key.robotHeadPower)

        // Generated once, then kept until "Regenerate code".
        if let stored = defaults.string(forKey: Key.accessCode), !stored.isEmpty {
            accessCode = stored
        } else {
            accessCode = HubConfig.randomAccessCode()
            defaults.set(accessCode, forKey: Key.accessCode)
        }
        #if DEBUG
        // `-AccessCode 1234` pins the code for automated tests (not persisted).
        if let pinned = defaults.volatileDomain(forName: UserDefaults.argumentDomain)["AccessCode"] {
            accessCode = String(describing: pinned)
        }
        #endif
    }

    func regenerateAccessCode() {
        var code = HubConfig.randomAccessCode()
        while code == accessCode { code = HubConfig.randomAccessCode() }
        accessCode = code
    }

    var hubConfig: HubConfig {
        let stun = stunURL.trimmingCharacters(in: .whitespaces)
        return HubConfig(
            maxSpeed: maxSpeed,
            maxTurn: maxTurn,
            allowTakeover: allowTakeover,
            requireCode: requireCode,
            accessCode: accessCode,
            requireVideoForDriving: requireVideoForDriving,
            congressMode: congressMode,
            congressAudio: congressAudio,
            iceServers: stun.isEmpty ? [] : [IceServer(url: stun)],
            maxMediaPeers: MediaEngine.maxPeers
        )
    }

    /// What `VideoRotationSource` needs.
    var rotationSettings: VideoRotationSource.Settings {
        .init(docked: displayOrientation == .docked, trim: cameraRotationTrim)
    }

    static func normalizedTrim(_ value: Int) -> Int {
        let rounded = Int((Double(value) / 90).rounded()) * 90
        return ((rounded % 360) + 360) % 360
    }

    private enum Key {
        static let displayOrientation = "displayOrientation"
        static let cameraRotationTrim = "cameraRotationTrim"
        static let maxSpeed = "maxSpeed"
        static let maxTurn = "maxTurn"
        static let requireCode = "requireCode"
        static let accessCode = "accessCode"
        static let allowTakeover = "allowTakeover"
        static let congressMode = "congressMode"
        static let congressAudio = "congressAudio"
        static let requireVideoForDriving = "requireVideoForDriving"
        static let stunURL = "stunURL"
        static let robotSource = "robotSource"
        static let showDebugPad = "showDebugPad"
        static let mirrorSelfPreview = "mirrorSelfPreview"
        static let showSelfPreview = "showSelfPreview"
        static let videoFill = "videoFill"
        static let robotHeadPower = "robotHeadPower"
    }
}

extension Comparable {
    func clamped(to range: ClosedRange<Self>) -> Self { min(max(self, range.lowerBound), range.upperBound) }
}
