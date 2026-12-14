import Foundation
import Network

/// The HTTP(S) + WebSocket server: one `NWListener` per port, all sharing one serial queue.
///
/// Each listener is either TLS (`secure`, needs a `ServerIdentity`) or plain TCP. The `secure`
/// flag travels with every connection to the hub, which reports it in `welcome.secure`.
/// A listener that fails (iOS tears listeners down around backgrounding, or the port is busy)
/// is recreated after 1 s, backing off to 10 s, until `stop()`.
public actor WebServer {
    public struct Listener: Sendable, Equatable {
        /// 0 = any free port (tests).
        public var port: UInt16
        public var secure: Bool

        public init(port: UInt16, secure: Bool) {
            self.port = port
            self.secure = secure
        }
    }

    public enum ListenerState: Sendable, Equatable {
        case starting
        case ready(port: UInt16)
        /// The listener can't run right now (no network); Network.framework keeps trying.
        case waiting(String)
        /// Failed; a restart is scheduled.
        case failed(String)
        case stopped
    }

    public struct ListenerStatus: Sendable, Equatable {
        public var listener: Listener
        public var state: ListenerState

        /// The bound port while ready.
        public var port: UInt16? {
            if case .ready(let port) = state { return port }
            return nil
        }
    }

    private struct Slot {
        var config: Listener
        /// The port to bind next time: the actual port once known, so URLs stay stable.
        var bindPort: UInt16
        var listener: NWListener?
        var state: ListenerState = .starting
        var generation = 0
        var backoff: Duration = .seconds(1)
    }

    private let identity: ServerIdentity?
    private let context: ConnectionContext
    private let maxWebSockets: Int
    private let maxConnections: Int
    private let queue = DispatchQueue(label: "doublekit.server.io")
    private var slots: [Slot] = []
    private var running = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var openConnections: [ObjectIdentifier: NWConnection] = [:]
    private var openWebSockets = 0

    /// Every listener status change. One consumer; only the newest value is kept.
    public nonisolated let statusUpdates: AsyncStream<[ListenerStatus]>
    private nonisolated let statusSink: AsyncStream<[ListenerStatus]>.Continuation

    /// - Parameters:
    ///   - hub: serves upgraded `/ws` connections.
    ///   - files: static files; `nil` answers 404 for everything but `/ws`, `/healthz`, `/cert`.
    ///   - identity: required for secure listeners; its certificate is served at `/cert`.
    ///   - maxWebSockets: concurrent WebSocket clients; more get 503.
    public init(
        hub: SessionHub,
        files: StaticFiles?,
        identity: ServerIdentity? = nil,
        maxWebSockets: Int = 8,
        maxConnections: Int = 64,
        maxHeaderBytes: Int = 16_384,
        maxMessageBytes: Int = 65_536
    ) {
        self.identity = identity
        self.maxWebSockets = maxWebSockets
        self.maxConnections = maxConnections
        context = ConnectionContext(
            hub: hub, files: files, certificateDER: identity?.certificateDER,
            maxHeaderBytes: maxHeaderBytes, maxMessageBytes: maxMessageBytes, headerTimeout: .seconds(10)
        )
        (statusUpdates, statusSink) = AsyncStream.makeStream(of: [ListenerStatus].self, bufferingPolicy: .bufferingNewest(1))
    }

    /// Starts the listeners and waits until each one is ready, waiting or failed (failed ones
    /// keep retrying in the background). Secure listeners are skipped without an identity.
    /// Calling it while running stops the old listeners first.
    @discardableResult
    public func start(_ listeners: [Listener]) async -> [ListenerStatus] {
        if running { stop() }
        running = true
        slots = listeners.filter { !$0.secure || identity != nil }.map { Slot(config: $0, bindPort: $0.port) }
        for index in slots.indices { startListener(index) }
        while running && slots.contains(where: { $0.state == .starting }) {
            await withCheckedContinuation { waiters.append($0) }
        }
        return statuses()
    }

    /// Waits until every open connection has finished on its own (e.g. after the hub queued
    /// close frames), or until `timeout` passes. Doesn't cancel anything; call `stop()` after.
    public func drain(timeout: Duration) async {
        let deadline = ContinuousClock.now + timeout
        while !openConnections.isEmpty, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(20))
        }
    }

    /// Cancels the listeners and every open connection, and makes a pending `start()` return.
    /// WebSocket clients should be closed through the hub first (`SessionHub.stop()`), so they get
    /// a close frame.
    public func stop() {
        running = false
        for index in slots.indices {
            slots[index].generation += 1
            slots[index].listener?.cancel()
            slots[index].listener = nil
            slots[index].state = .stopped
        }
        for connection in openConnections.values { connection.cancel() }
        openConnections = [:]
        // A pending `start()` returns now instead of waiting for listeners that were cancelled.
        stateChanged()
    }

    public func statuses() -> [ListenerStatus] {
        slots.map { ListenerStatus(listener: $0.config, state: $0.state) }
    }

    // MARK: Listeners

    private func startListener(_ index: Int) {
        guard running else { return }
        slots[index].generation += 1
        let generation = slots[index].generation
        let config = slots[index].config
        let parameters: NWParameters
        if config.secure, let identity {
            parameters = TLSParameters.secure(identity: identity)
        } else {
            parameters = TLSParameters.plain()
        }
        let port = NWEndpoint.Port(rawValue: slots[index].bindPort) ?? .any
        let listener: NWListener
        do {
            listener = try NWListener(using: parameters, on: port)
        } catch {
            listenerFailed(index, generation: generation, message: "\(error)")
            return
        }
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else {
                connection.cancel()
                return
            }
            Task { await self.accept(connection, secure: config.secure) }
        }
        listener.stateUpdateHandler = { [weak self, weak listener] state in
            let port = listener?.port
            Task { await self?.listenerStateChanged(index, generation: generation, state: state, port: port) }
        }
        slots[index].listener = listener
        slots[index].state = .starting
        listener.start(queue: queue)
    }

    private func listenerStateChanged(_ index: Int, generation: Int, state: NWListener.State, port: NWEndpoint.Port?) {
        guard running, slots.indices.contains(index), slots[index].generation == generation else { return }
        switch state {
        case .ready:
            let bound = port?.rawValue ?? slots[index].bindPort
            slots[index].bindPort = bound
            slots[index].state = .ready(port: bound)
            slots[index].backoff = .seconds(1)
        case .waiting(let error):
            slots[index].state = .waiting("\(error)")
        case .failed(let error):
            listenerFailed(index, generation: generation, message: "\(error)")
            return
        default:
            return
        }
        stateChanged()
    }

    private func listenerFailed(_ index: Int, generation: Int, message: String) {
        slots[index].listener?.cancel()
        slots[index].listener = nil
        slots[index].state = .failed(message)
        let delay = slots[index].backoff
        slots[index].backoff = min(delay * 2, .seconds(10))
        stateChanged()
        Task { [weak self] in
            try? await Task.sleep(for: delay)
            await self?.restart(index, generation: generation)
        }
    }

    private func restart(_ index: Int, generation: Int) {
        guard running, slots.indices.contains(index), slots[index].generation == generation else { return }
        startListener(index)
    }

    private func stateChanged() {
        let ready = waiters
        waiters = []
        for waiter in ready { waiter.resume() }
        publish()
    }

    private func publish() {
        statusSink.yield(statuses())
    }

    // MARK: Connections

    private func accept(_ connection: NWConnection, secure: Bool) {
        guard running, openConnections.count < maxConnections else {
            connection.cancel()
            return
        }
        let key = ObjectIdentifier(connection)
        openConnections[key] = connection
        let handler = HTTPConnection(connection: connection, secure: secure, queue: queue, context: context, server: self)
        Task {
            await handler.run()
            self.connectionFinished(key)
        }
    }

    private func connectionFinished(_ key: ObjectIdentifier) {
        openConnections[key] = nil
    }

    func reserveWebSocket() -> Bool {
        guard openWebSockets < maxWebSockets else { return false }
        openWebSockets += 1
        return true
    }

    func releaseWebSocket() {
        openWebSockets = max(openWebSockets - 1, 0)
    }
}
