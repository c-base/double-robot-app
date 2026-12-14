import Foundation

/// Everything the app needs in one object: the session hub (with its drive loop) and the web
/// server, wired to a robot and an optional media engine.
///
/// ```swift
/// let identity = try ServerIdentity.load(pkcs12: p12URL, passphrase: "doublerobot")
/// let server = DoubleServer(
///     robot: robot,
///     media: mediaEngine,                       // nil → offers get error media_unavailable
///     configuration: .init(webRoot: webURL, identity: identity, hub: hubConfig),
///     ipadStatus: { await MainActor.run { DeviceStatus.current() } }
/// )
/// await server.start()                         // on scenePhase .active
/// for await event in server.hub.events { … }   // UI
/// await server.hub.updateConfig(newConfig)     // settings changed
/// await server.stop()                          // on leaving .active: closes clients, stops robot
/// ```
public actor DoubleServer {
    public struct Configuration: Sendable {
        /// Folder with `index.html`; `nil` serves only `/ws`, `/healthz` and `/cert`.
        public var webRoot: URL?
        /// Plain HTTP port (`nil` = off). Serves the same UI, `ws://`, and `/cert`.
        public var httpPort: UInt16?
        /// HTTPS port (`nil` = off). Needs `identity`.
        public var httpsPort: UInt16?
        public var identity: ServerIdentity?
        public var hub: HubConfig
        public var timings: HubTimings
        /// Concurrent WebSocket clients; more get HTTP 503.
        public var maxClients: Int

        public init(
            webRoot: URL?,
            httpPort: UInt16? = 8080,
            httpsPort: UInt16? = 8443,
            identity: ServerIdentity? = nil,
            hub: HubConfig = HubConfig(),
            timings: HubTimings = HubTimings(),
            maxClients: Int = 8
        ) {
            self.webRoot = webRoot
            self.httpPort = httpPort
            self.httpsPort = httpsPort
            self.identity = identity
            self.hub = hub
            self.timings = timings
            self.maxClients = maxClients
        }
    }

    public nonisolated let hub: SessionHub
    public nonisolated let robot: any RobotController
    private let web: WebServer
    private let listeners: [WebServer.Listener]

    public init(
        robot: any RobotController,
        media: (any MediaSignaling)? = nil,
        configuration: Configuration,
        ipadStatus: @escaping SessionHub.IPadStatusProvider = SessionHub.processInfoStatus
    ) {
        self.robot = robot
        hub = SessionHub(
            robot: robot, media: media, config: configuration.hub, timings: configuration.timings,
            ipadStatus: ipadStatus
        )
        web = WebServer(
            hub: hub,
            files: configuration.webRoot.map { StaticFiles(root: $0) },
            identity: configuration.identity,
            maxWebSockets: configuration.maxClients
        )
        var listeners: [WebServer.Listener] = []
        if let port = configuration.httpsPort, configuration.identity != nil {
            listeners.append(.init(port: port, secure: true))
        }
        if let port = configuration.httpPort { listeners.append(.init(port: port, secure: false)) }
        self.listeners = listeners
    }

    /// Starts the robot (`robot.start()`, safe to repeat), the hub and the listeners. Returns
    /// the listener states; a failed listener keeps retrying in the background.
    @discardableResult
    public func start() async -> [WebServer.ListenerStatus] {
        await robot.start()
        await hub.start()
        return await web.start(listeners)
    }

    /// Closes every client (with a close frame), stops the robot, then closes the listeners.
    /// The robot stays connected; call `robot.shutdown()` separately to release it.
    public func stop() async {
        await hub.stop()
        // Give the queued 1001 close frames a moment to reach the browsers before the
        // connections are cancelled; otherwise they see 1006 instead of "server stopping".
        await web.drain(timeout: .milliseconds(500))
        await web.stop()
    }

    public func listenerStatuses() async -> [WebServer.ListenerStatus] {
        await web.statuses()
    }

    /// Listener status changes (ready, failed, restarted). One consumer.
    public nonisolated var listenerUpdates: AsyncStream<[WebServer.ListenerStatus]> {
        web.statusUpdates
    }
}
