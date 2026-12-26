import DoubleKit
import Foundation
import Observation
import os
import UIKit

/// Composition root: builds the robot, the media engine and the server, runs them while the
/// scene is active, and turns hub events into UI state.
@MainActor
@Observable
final class AppModel {
    struct LogLine: Identifiable, Equatable {
        let id = UUID()
        let time: Date
        let text: String
    }

    let settings: AppSettings
    let interfaceOrientation = InterfaceOrientationObserver()
    let httpPort: UInt16
    let httpsPort: UInt16

    private(set) var media: MediaEngine
    private(set) var server: DoubleServer
    private(set) var robot: any RobotController
    private(set) var robotKind: RobotFactory.Kind

    // UI state
    private(set) var isActive = false
    private(set) var robotStatus = RobotStatus.disconnected
    private(set) var clients: [HubClient] = []
    private(set) var driver: HubClient?
    private(set) var listeners: [WebServer.ListenerStatus] = []
    private(set) var addresses: [NetworkInfo.Address] = []
    /// The latest driver input, throttled to 10 Hz for the HUD.
    private(set) var driveInput: DriveInput?
    /// What the drive loop sends to the robot, polled at 4 Hz.
    private(set) var outputs = RobotOutputs.stopped
    /// `SimulatedRobot` only: where it has driven to.
    private(set) var simulatedPose: SimulatedRobot.Pose?
    /// `ExternalAccessoryRobot` only.
    private(set) var accessoryDiagnostics: AccessoryDiagnostics?
    private(set) var ipadStatus = IPadStatus()
    private(set) var log: [LogLine] = []
    /// Set for a few seconds after an E-STOP, for the HUD banner.
    private(set) var emergencyStopNotice: EmergencyStopNotice?
    /// Counts E-STOPs; the debug pad stops its send loops when it changes.
    private(set) var emergencyStopCount = 0
    /// Set when the TLS identity couldn't be loaded (HTTPS is then off).
    private(set) var identityError: String?

    @ObservationIgnored private let logger = Logger(subsystem: "doublerobot", category: "app")
    @ObservationIgnored private let identity: ServerIdentity?
    @ObservationIgnored private let webRoot: URL?
    @ObservationIgnored private var builtSource: RobotSource
    @ObservationIgnored private var appliedConfig: HubConfig?
    @ObservationIgnored private var appliedOrientation: DisplayOrientation?
    /// The head power last handed to the current robot (nil = none yet).
    @ObservationIgnored private var appliedHeadPower: Bool?
    @ObservationIgnored private var consumers: [Task<Void, Never>] = []
    @ObservationIgnored private var poller: Task<Void, Never>?
    @ObservationIgnored private var lifecycle: Task<Void, Never>?
    @ObservationIgnored private var lastDrivePublish: ContinuousClock.Instant?
    @ObservationIgnored private var networkWatcher: NetworkWatcher?
    @ObservationIgnored private var noticeExpiry: Task<Void, Never>?

    init(settings: AppSettings = AppSettings()) {
        self.settings = settings
        let defaults = UserDefaults.standard
        httpPort = Self.port(defaults.integer(forKey: "HTTPPort"), default: 8080)
        httpsPort = Self.port(defaults.integer(forKey: "HTTPSPort"), default: 8443)
        webRoot = Self.webRoot()

        var identityError: String?
        do {
            identity = try TLSIdentity.loadBundled()
        } catch {
            identity = nil
            identityError = String(describing: error)
        }
        self.identityError = identityError

        builtSource = settings.robotSource
        let stack = Self.makeStack(
            settings: settings, identity: identity, webRoot: webRoot, httpPort: httpPort, httpsPort: httpsPort)
        (robot, robotKind, media, server) = stack

        if let identityError { note("HTTPS off: \(identityError)") }
        interfaceOrientation.onChange = { [weak self] orientation in
            self?.media.rotation.setInterfaceOrientation(orientation)
        }
        startConsumers()
        applySettings()
        trackSettings()
        refreshAddresses()
        networkWatcher = NetworkWatcher { [weak self] in self?.refreshAddresses() }
    }

    // MARK: Building

    private static func makeStack(
        settings: AppSettings, identity: ServerIdentity?, webRoot: URL?, httpPort: UInt16, httpsPort: UInt16
    ) -> (any RobotController, RobotFactory.Kind, MediaEngine, DoubleServer) {
        let robot = RobotFactory.make(settings.robotSource)
        let kind = RobotFactory.resolve(settings.robotSource)
        let media = MediaEngine()
        media.congressMode = settings.congressMode
        media.rotation.update(settings.rotationSettings)
        let server = DoubleServer(
            robot: robot,
            media: media,
            configuration: .init(
                webRoot: webRoot,
                httpPort: httpPort,
                httpsPort: identity == nil ? nil : httpsPort,
                identity: identity,
                hub: settings.hubConfig
            ),
            ipadStatus: { await MainActor.run { DeviceStatus.current() } }
        )
        return (robot, kind, media, server)
    }

    private static func port(_ value: Int, default fallback: UInt16) -> UInt16 {
        (1...Int(UInt16.max)).contains(value) ? UInt16(value) : fallback
    }

    private static func webRoot() -> URL? {
        #if DEBUG
        // `run-sim` sets WEB_ROOT to the repo's Web/ folder for live edits.
        if let path = ProcessInfo.processInfo.environment["WEB_ROOT"],
           FileManager.default.fileExists(atPath: path + "/index.html") {
            return URL(fileURLWithPath: path, isDirectory: true)
        }
        #endif
        return Bundle.main.url(forResource: "Web", withExtension: nil)
    }

    /// Consumes the hub's events, listener updates and (for the real robot) diagnostics.
    /// Each stream has one consumer for the life of its server.
    private func startConsumers() {
        for task in consumers { task.cancel() }
        let hubEvents = server.hub.events
        let listenerUpdates = server.listenerUpdates
        consumers = [
            Task { [weak self] in
                for await event in hubEvents { self?.handle(event) }
            },
            Task { [weak self] in
                for await statuses in listenerUpdates { self?.listenersChanged(statuses) }
            },
        ]
        accessoryDiagnostics = nil
        #if canImport(ExternalAccessory)
        if let accessory = robot as? ExternalAccessoryRobot {
            let updates = accessory.diagnosticsUpdates()
            consumers.append(Task { [weak self] in
                for await diagnostics in updates { self?.accessoryDiagnostics = diagnostics }
            })
        }
        #endif
    }

    // MARK: Lifecycle

    /// The scene became active: start everything.
    func becameActive() {
        UIApplication.shared.isIdleTimerDisabled = true
        UIDevice.current.isBatteryMonitoringEnabled = true
        OrientationController.shared.requestUpdate()
        LocalNetworkPrompt.triggerOnce()
        guard !isActive else { return }
        isActive = true
        enqueue { model in
            model.media.start()
            let statuses = await model.server.start()
            model.listenersChanged(statuses)
            model.startPoller()
            model.note("server started")
        }
    }

    /// The scene left `.active` (inactive or background): stop the robot, close every client.
    func resignedActive() {
        UIApplication.shared.isIdleTimerDisabled = false
        guard isActive else { return }
        isActive = false
        enqueue { model in
            model.poller?.cancel()
            await model.server.hub.emergencyStop()
            await model.server.stop()
            model.media.stop()
            model.note("server stopped")
        }
    }

    /// The scene went to the background: also release the robot connection.
    func enteredBackground() {
        resignedActive()
        enqueue { model in await model.robot.shutdown() }
    }

    /// Runs lifecycle steps one after another.
    private func enqueue(_ step: @escaping @MainActor (AppModel) async -> Void) {
        let previous = lifecycle
        lifecycle = Task { [weak self] in
            await previous?.value
            guard let self else { return }
            await step(self)
        }
    }

    /// Rebuilds robot, media and server (robot source changed).
    private func rebuild() {
        enqueue { model in
            let wasActive = model.isActive
            model.poller?.cancel()
            await model.server.hub.emergencyStop()
            await model.server.stop()
            await model.robot.shutdown()
            model.media.shutdown()
            for task in model.consumers { task.cancel() }

            model.builtSource = model.settings.robotSource
            let stack = Self.makeStack(
                settings: model.settings, identity: model.identity, webRoot: model.webRoot,
                httpPort: model.httpPort, httpsPort: model.httpsPort)
            (model.robot, model.robotKind, model.media, model.server) = stack
            model.media.rotation.setInterfaceOrientation(model.interfaceOrientation.orientation)
            model.appliedConfig = model.settings.hubConfig
            model.appliedHeadPower = nil
            model.robotStatus = .disconnected
            model.clients = []
            model.driver = nil
            model.simulatedPose = nil
            model.startConsumers()
            model.applySettings()
            if wasActive {
                model.media.start()
                model.listenersChanged(await model.server.start())
                model.startPoller()
            }
            model.note("robot source: \(model.settings.robotSource.label)")
        }
    }

    // MARK: Settings

    private func trackSettings() {
        withObservationTracking {
            _ = settings.hubConfig
            _ = settings.rotationSettings
            _ = settings.displayOrientation
            _ = settings.robotSource
            _ = settings.robotHeadPower
        } onChange: { [weak self] in
            Task { @MainActor in
                self?.applySettings()
                self?.trackSettings()
            }
        }
    }

    private func applySettings() {
        media.rotation.update(settings.rotationSettings)
        let stun = settings.stunURL.trimmingCharacters(in: .whitespaces)
        media.iceServers = stun.isEmpty ? [] : [stun]
        if appliedOrientation != settings.displayOrientation {
            appliedOrientation = settings.displayOrientation
            OrientationController.shared.apply(settings.displayOrientation)
        }
        let config = settings.hubConfig
        if config != appliedConfig {
            let modeChanged = media.congressMode != config.congressMode
            appliedConfig = config
            if modeChanged {
                // Close video senders before the hub admits anyone under the new policy.
                media.stop()
                media.congressMode = config.congressMode
            }
            let hub = server.hub
            enqueue { model in
                guard model.server.hub === hub else { return }
                await hub.updateConfig(config)
                if modeChanged, model.isActive, model.settings.congressMode == config.congressMode {
                    model.media.start()
                }
            }
        }
        if settings.robotHeadPower != appliedHeadPower {
            let on = settings.robotHeadPower
            appliedHeadPower = on
            let robot = robot
            Task { await robot.setHeadPower(on) }
            note("robot USB power: \(on ? "on" : "off")")
        }
        if settings.robotSource != builtSource {
            builtSource = settings.robotSource
            rebuild()
        }
    }

    // MARK: Events

    private func handle(_ event: HubEvent) {
        switch event {
        case .clientsChanged(let clients):
            self.clients = clients
        case .driverChanged(let driver, let reason):
            self.driver = driver
            if let driver {
                note("driver: \(driver.name ?? driver.id.rawValue) (\(reason.rawValue))")
            } else if reason != .left || !clients.isEmpty {
                note("no driver (\(reason.rawValue))")
            }
        case .driveInput(let input):
            let now = ContinuousClock.now
            let isZero = input.throttle == 0 && input.turn == 0
            if isZero || input.result != driveInput?.result || lastDrivePublish.map({ now - $0 >= .milliseconds(100) }) ?? true {
                driveInput = input
                lastDrivePublish = now
            }
        case .emergencyStop(let by):
            note("STOP from \(by?.rawValue ?? "Local operator")")
            emergencyStopped(by: by)
        case .robotStatus(let status):
            if status.connected != robotStatus.connected {
                note(status.connected ? "robot connected" : "robot disconnected")
            }
            robotStatus = status
        case .error(let message):
            note(message)
        }
    }

    private func emergencyStopped(by client: ClientID?) {
        emergencyStopCount += 1
        let name = client.map { id in clients.first { $0.id == id }?.name ?? "Guest" } ?? "Local operator"
        let notice = EmergencyStopNotice(by: name)
        emergencyStopNotice = notice
        noticeExpiry?.cancel()
        noticeExpiry = Task { [weak self] in
            try? await Task.sleep(for: .seconds(4))
            guard let self, !Task.isCancelled, emergencyStopNotice == notice else { return }
            emergencyStopNotice = nil
        }
    }

    private func listenersChanged(_ statuses: [WebServer.ListenerStatus]) {
        listeners = statuses
        for status in statuses {
            if case .failed(let reason) = status.state {
                note("\(status.listener.secure ? "HTTPS" : "HTTP") :\(status.listener.port) failed: \(reason)")
            }
        }
    }

    private func startPoller() {
        poller?.cancel()
        poller = Task { [weak self] in
            var tick = 0
            while !Task.isCancelled {
                guard let self else { return }
                let hub = server.hub
                let previous = outputs
                outputs = await hub.robotOutputs()
                if let simulated = robot as? SimulatedRobot {
                    simulatedPose = await simulated.pose
                }
                if outputs.isStopped != previous.isStopped { logMotion() }
                if tick % 4 == 0 { ipadStatus = DeviceStatus.current() }
                tick += 1
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
    }

    private func logMotion() {
        var text = outputs.isStopped
            ? "robot outputs stopped"
            : String(format: "robot outputs throttle %.2f turn %.2f pole %@", outputs.throttle, outputs.turn, outputs.pole.rawValue)
        if let pose = simulatedPose {
            text += String(format: "; simulated pose x %.2f m, y %.2f m, heading %.0f°", pose.x, pose.y, pose.heading * 180 / .pi)
        }
        note(text)
    }

    private func refreshAddresses() {
        addresses = NetworkInfo.ipv4Addresses()
    }

    func note(_ text: String) {
        logger.notice("\(text, privacy: .public)")
        log.append(LogLine(time: Date(), text: text))
        if log.count > 50 { log.removeFirst(log.count - 50) }
    }

    // MARK: Derived

    /// Browsers (not the local pad).
    var remoteClients: [HubClient] { clients.filter { !$0.isLocal } }

    var httpsEnabled: Bool { identity != nil }

    /// `https://ip:port` for each address (or `http://` when HTTPS is off).
    var browserURLs: [String] {
        addresses.map { address in
            httpsEnabled ? "https://\(address.ip):\(httpsPort)" : "http://\(address.ip):\(httpPort)"
        }
    }

    /// The URL in the QR code: the first address, with the access code in the fragment.
    var qrURL: String? {
        guard let base = browserURLs.first else { return nil }
        return settings.requireCode ? "\(base)/#code=\(settings.accessCode)" : base
    }

    // MARK: Local pad

    var hub: SessionHub { server.hub }
}

struct EmergencyStopNotice: Equatable {
    let id = UUID()
    /// Who pressed it: a browser's name, "Guest" or "Local operator".
    let by: String
}
