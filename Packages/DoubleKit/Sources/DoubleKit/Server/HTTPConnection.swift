import Foundation
import Network

/// What every connection needs from the server.
struct ConnectionContext: Sendable {
    let hub: SessionHub
    let files: StaticFiles?
    let certificateDER: Data?
    let maxHeaderBytes: Int
    let maxMessageBytes: Int
    let headerTimeout: Duration
}

/// One accepted connection: reads one request head, then either answers it and closes
/// (`Connection: close`), or upgrades `/ws` and hands the socket to the hub until it closes.
///
/// Routes: `/ws` (WebSocket), `/healthz` (`ok`), `/cert` (the server certificate, DER, if
/// configured), everything else from `StaticFiles`. A `Host` that isn't an IP literal,
/// `localhost` or a `.local` name gets 403 (DNS rebinding).
actor HTTPConnection {
    private let connection: NWConnection
    private let secure: Bool
    private let queue: DispatchQueue
    private let context: ConnectionContext
    private let server: WebServer

    init(connection: NWConnection, secure: Bool, queue: DispatchQueue, context: ConnectionContext, server: WebServer) {
        self.connection = connection
        self.secure = secure
        self.queue = queue
        self.context = context
        self.server = server
    }

    func run() async {
        let connection = connection
        do {
            try await connection.startAndWaitReady(queue: queue)
            let timeout = context.headerTimeout
            let watchdog = Task {
                try await Task.sleep(for: timeout)
                connection.cancel()
            }
            let head = await readHead()
            watchdog.cancel()
            guard let (request, leftover) = head else { return }
            try await route(request, leftover: leftover)
        } catch {
            connection.cancel()
        }
    }

    /// Reads until the request head is complete. Sends an error response and returns `nil` on
    /// bad input, EOF or a receive error.
    private func readHead() async -> (HTTPRequest, [UInt8])? {
        var parser = HTTPRequestParser(maxHeaderBytes: context.maxHeaderBytes)
        do {
            while true {
                guard let chunk = try await connection.receiveChunk() else {
                    connection.cancel()
                    return nil
                }
                if let parsed = try parser.feed(chunk) { return parsed }
            }
        } catch let error as HTTPParseError {
            let status =
                switch error {
                case .headersTooLarge: 431
                case .malformed: 400
                case .unsupportedVersion: 505
                }
            try? await respond(.error(status), head: false)
            return nil
        } catch {
            connection.cancel()
            return nil
        }
    }

    private func route(_ request: HTTPRequest, leftover: [UInt8]) async throws {
        let isHead = request.method == "HEAD"
        // DNS rebinding: only answer requests addressed to an IP, localhost or a .local name.
        guard WebSocketHandshake.hostAllowed(request) else {
            try await respond(.error(403), head: isHead)
            return
        }
        switch request.path {
        case "/ws":
            try await upgrade(request, leftover: leftover)
        case "/mode":
            let config = await context.hub.config
            let mode = config.congressMode ? "congress" : "normal"
            let audio = HTTPHeader("X-Audio-Enabled", config.audioEnabled ? "true" : "false")
            try await respond(methodAllowed(request) ?? .text(200, mode, headers: [audio]), head: isHead)
        case "/healthz":
            try await respond(methodAllowed(request) ?? .text(200, "ok\n"), head: isHead)
        case "/cert":
            if let error = methodAllowed(request) {
                try await respond(error, head: isHead)
            } else if let der = context.certificateDER {
                try await respond(HTTPResponse(status: 200, headers: [
                    HTTPHeader("Content-Type", "application/x-x509-ca-cert"),
                    HTTPHeader("Content-Disposition", #"attachment; filename="double-robot.cer""#),
                ], body: der), head: isHead)
            } else {
                try await respond(.error(404), head: isHead)
            }
        default:
            try await respond(context.files?.response(for: request) ?? .error(404), head: isHead)
        }
    }

    private func upgrade(_ request: HTTPRequest, leftover: [UInt8]) async throws {
        let key: String
        switch WebSocketHandshake.validate(request) {
        case .failure(let error):
            try await respond(error.response, head: false)
            return
        case .success(let k):
            key = k
        }
        guard await server.reserveWebSocket() else {
            try await respond(.text(503, "too many clients\n"), head: false)
            return
        }
        do {
            try await connection.sendAsync(WebSocketHandshake.response(key: key))
        } catch {
            await server.releaseWebSocket()
            throw error
        }
        let session = WebSocketSession(connection: connection, initialBytes: leftover, maxMessageBytes: context.maxMessageBytes)
        await session.start()
        await context.hub.serve(session, secure: secure)
        session.close(code: WSCloseCode.normal, reason: "")
        await server.releaseWebSocket()
    }

    private func methodAllowed(_ request: HTTPRequest) -> HTTPResponse? {
        request.method == "GET" || request.method == "HEAD"
            ? nil : .error(405, headers: [HTTPHeader("Allow", "GET, HEAD")])
    }

    private func respond(_ response: HTTPResponse, head: Bool) async throws {
        defer { connection.cancel() }
        try await connection.sendFinal(response.serialized(includeBody: !head))
    }
}
