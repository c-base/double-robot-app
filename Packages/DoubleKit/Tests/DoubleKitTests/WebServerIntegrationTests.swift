import Foundation
import Network
import os
import Testing
@testable import DoubleKit

/// Real listeners on ephemeral ports, real clients (URLSession and raw TCP).
@Suite(.serialized, .timeLimit(.minutes(1))) struct WebServerIntegrationTests {
    let robot = FakeRobot()

    private func makeWebRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("doublekit-web-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root.appendingPathComponent("js"), withIntermediateDirectories: true)
        try Data("<!doctype html><title>Double</title>".utf8).write(to: root.appendingPathComponent("index.html"))
        try Data("console.log(1)".utf8).write(to: root.appendingPathComponent("js/main.js"))
        try Data("outside".utf8).write(to: root.deletingLastPathComponent().appendingPathComponent("doublekit-secret.txt"))
        return root
    }

    private func startServer(identity: ServerIdentity? = nil) async throws -> (DoubleServer, http: UInt16, https: UInt16?) {
        let server = DoubleServer(
            robot: robot,
            configuration: .init(
                webRoot: try makeWebRoot(), httpPort: 0, httpsPort: identity == nil ? nil : 0, identity: identity,
                hub: HubConfig(requireCode: false), timings: .fast
            )
        )
        let statuses = await server.start()
        let http = try #require(statuses.first { !$0.listener.secure }?.port, "\(statuses)")
        let https = statuses.first { $0.listener.secure }?.port
        return (server, http, https)
    }

    @Test func congressModeAvailableBeforeJoin() async throws {
        let (server, port, _) = try await startServer()
        defer { Task { await server.stop() } }
        let url = URL(string: "http://127.0.0.1:\(port)/mode")!
        let (normal, normalResponse) = try await URLSession.shared.data(from: url)
        #expect(String(decoding: normal, as: UTF8.self) == "normal")
        #expect((normalResponse as? HTTPURLResponse)?.value(forHTTPHeaderField: "X-Audio-Enabled") == "true")
        await server.hub.updateConfig(HubConfig(congressMode: true))
        let (congress, silentResponse) = try await URLSession.shared.data(from: url)
        #expect(String(decoding: congress, as: UTF8.self) == "congress")
        #expect((silentResponse as? HTTPURLResponse)?.value(forHTTPHeaderField: "X-Audio-Enabled") == "false")
        await server.hub.updateConfig(HubConfig(congressMode: true, congressAudio: true))
        let (_, audioResponse) = try await URLSession.shared.data(from: url)
        #expect((audioResponse as? HTTPURLResponse)?.value(forHTTPHeaderField: "X-Audio-Enabled") == "true")
    }

    @Test func servesStaticFilesHealthAndCert() async throws {
        let (server, port, _) = try await startServer()
        defer { Task { await server.stop() } }
        let base = "http://127.0.0.1:\(port)"

        let (health, healthResponse) = try await URLSession.shared.data(from: URL(string: "\(base)/healthz")!)
        #expect(String(decoding: health, as: UTF8.self) == "ok\n")
        #expect((healthResponse as? HTTPURLResponse)?.statusCode == 200)

        let (index, indexResponse) = try await URLSession.shared.data(from: URL(string: "\(base)/")!)
        #expect(String(decoding: index, as: UTF8.self).contains("<title>Double</title>"))
        #expect((indexResponse as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Type") == "text/html; charset=utf-8")
        #expect((indexResponse as? HTTPURLResponse)?.value(forHTTPHeaderField: "Cache-Control") == "no-store")

        let (_, scriptResponse) = try await URLSession.shared.data(from: URL(string: "\(base)/js/main.js")!)
        #expect((scriptResponse as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Type") == "text/javascript; charset=utf-8")

        // No identity configured → no /cert.
        let (_, certResponse) = try await URLSession.shared.data(from: URL(string: "\(base)/cert")!)
        #expect((certResponse as? HTTPURLResponse)?.statusCode == 404)

        // Raw requests, so nothing normalizes the path first.
        #expect(try await rawRequest(port: port, "GET /../doublekit-secret.txt HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n").hasPrefix("HTTP/1.1 404"))
        #expect(try await rawRequest(port: port, "GET /%2e%2e/doublekit-secret.txt HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n").hasPrefix("HTTP/1.1 404"))
        #expect(try await rawRequest(port: port, "BROKEN\r\n\r\n").hasPrefix("HTTP/1.1 400"))
        #expect(try await rawRequest(port: port, "GET /ws HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n").hasPrefix("HTTP/1.1 426"))
        let crossSite = "GET /ws HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nOrigin: https://evil.example\r\nUpgrade: websocket\r\n"
            + "Connection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n"
        #expect(try await rawRequest(port: port, crossSite).hasPrefix("HTTP/1.1 403"))
    }

    /// DNS rebinding: a page on attacker.example (resolving to the iPad) sends Host and Origin
    /// naming attacker.example. Refused for /ws and for everything else.
    @Test func rebindingHostIsForbidden() async throws {
        let (server, port, _) = try await startServer()
        defer { Task { await server.stop() } }
        let upgrade = "GET /ws HTTP/1.1\r\nHost: attacker.example:\(port)\r\nOrigin: http://attacker.example:\(port)\r\n"
            + "Upgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n"
            + "Sec-WebSocket-Version: 13\r\n\r\n"
        #expect(try await rawRequest(port: port, upgrade).hasPrefix("HTTP/1.1 403"))
        #expect(try await rawRequest(port: port, "GET / HTTP/1.1\r\nHost: attacker.example:\(port)\r\n\r\n").hasPrefix("HTTP/1.1 403"))
        #expect(try await rawRequest(port: port, "GET /healthz HTTP/1.1\r\n\r\n").hasPrefix("HTTP/1.1 403"))
        // The ways people really reach the iPad still work.
        for host in ["127.0.0.1:\(port)", "localhost:\(port)", "double-ipad.local:\(port)", "[::1]:\(port)"] {
            #expect(try await rawRequest(port: port, "GET /healthz HTTP/1.1\r\nHost: \(host)\r\n\r\n").hasPrefix("HTTP/1.1 200"), "\(host)")
        }
    }

    /// `stop()` while `start()` waits for its listeners: `start()` returns instead of hanging.
    @Test func stopReleasesPendingStart() async throws {
        let hub = SessionHub(robot: robot, config: HubConfig(requireCode: false), timings: .fast)
        // The race needs stop() to land while the listener is still starting; retry until it does.
        var caught = false
        for _ in 0..<50 where !caught {
            let server = WebServer(hub: hub, files: nil)
            let returned = OSAllocatedUnfairLock(initialState: false)
            Task {
                await server.start([.init(port: 0, secure: false)])
                returned.withLock { $0 = true }
            }
            while await server.statuses().isEmpty { await Task.yield() }
            caught = await server.statuses().first?.state == .starting
            await server.stop()
            // Polled rather than awaited: a start() that never returns must fail the test, not hang it.
            try await eventually(timeout: .seconds(2), "start() returning after stop()") { returned.withLock { $0 } }
        }
        #expect(caught, "stop() never ran while a listener was starting")
    }

    @Test func webSocketJoinDriveAndCloseStopsRobot() async throws {
        let (server, port, _) = try await startServer()
        defer { Task { await server.stop() } }
        let task = URLSession.shared.webSocketTask(with: URL(string: "ws://127.0.0.1:\(port)/ws")!)
        task.resume()
        try await task.send(.string(joinJSON(key: "integration")))
        let welcome = try await receive(task, type: "welcome")
        #expect(welcome["role"] as? String == "driver")
        #expect(welcome["secure"] as? Bool == false)

        try await task.send(.string(#"{"type":"ping","t":42}"#))
        #expect(try await receive(task, type: "pong")["t"] as? Double == 42)

        // WebSocket-level ping → pong.
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            task.sendPing { error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume() }
            }
        }

        try await task.send(.string(driveJSON(1, 0.5)))
        try await eventually("scaled drive") { await robot.lastDrive == (0.6, 0.35) }

        let stops = await robot.stopCount
        task.cancel(with: .goingAway, reason: nil)
        try await eventually("robot stopped after close") {
            let stopped = await robot.lastDrive == (0, 0)
            return await robot.stopCount > stops && stopped
        }
        try await eventually { await server.hub.clients().isEmpty }
    }

    @Test func serverStopSendsGoingAwayBeforeCancelling() async throws {
        let (server, port, _) = try await startServer()
        let task = URLSession.shared.webSocketTask(with: URL(string: "ws://127.0.0.1:\(port)/ws")!)
        task.resume()
        try await task.send(.string(joinJSON(key: "stopping")))
        _ = try await receive(task, type: "welcome")
        await server.stop()
        await #expect(throws: (any Error).self) {
            for _ in 0..<50 { _ = try await task.receive() }
        }
        #expect(task.closeCode == .goingAway)
    }

    @Test func oversizedMessageClosesWith1009() async throws {
        let (server, port, _) = try await startServer()
        defer { Task { await server.stop() } }
        let task = URLSession.shared.webSocketTask(with: URL(string: "ws://127.0.0.1:\(port)/ws")!)
        task.resume()
        try await task.send(.string(joinJSON(key: "big")))
        _ = try await receive(task, type: "welcome")
        try await task.send(.string(String(repeating: "x", count: 100_000)))
        await #expect(throws: (any Error).self) {
            for _ in 0..<50 { _ = try await task.receive() }
        }
        #expect(task.closeCode == .messageTooBig)
    }

    @Test func rawFragmentedFramesRightAfterTheHandshake() async throws {
        let (server, port, _) = try await startServer()
        defer { Task { await server.stop() } }
        let mask: [UInt8] = [1, 2, 3, 4]
        let join = Array(joinJSON(key: "raw").utf8)
        let split = join.count / 2
        let request = "GET /ws HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nOrigin: http://127.0.0.1:\(port)\r\nUpgrade: websocket\r\n"
            + "Connection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n"
        // The join arrives in the same packet as the request head, in two fragments with a ping between.
        var bytes = Array(request.utf8)
        bytes += WSFrameEncoder.encode(.text, join[..<split], fin: false, mask: mask)
        bytes += WSFrameEncoder.encode(.ping, Array("hi".utf8), mask: mask)
        bytes += WSFrameEncoder.encode(.continuation, join[split...], fin: true, mask: mask)

        let connection = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!, using: .tcp)
        let queue = DispatchQueue(label: "test.raw")
        try await connection.startAndWaitReady(queue: queue)
        defer { connection.cancel() }
        try await connection.sendAsync(Data(bytes))

        var received: [UInt8] = []
        var reader = WSReader(maxMessageBytes: 1 << 20, requireMask: false)
        var headerDone = false
        var sawPong = false
        var welcome: JSONObject?
        while welcome == nil || !sawPong {
            guard let chunk = try await connection.receiveChunk() else { break }
            if !headerDone {
                received += chunk
                guard let end = received.firstRange(of: Array("\r\n\r\n".utf8)) else { continue }
                let head = String(decoding: received[..<end.lowerBound], as: UTF8.self)
                #expect(head.hasPrefix("HTTP/1.1 101"))
                #expect(head.contains("Sec-WebSocket-Accept: s3pPLMBiTxaQ9kYGzzhZRbK+xOo="))
                reader.append(received[end.upperBound...])
                headerDone = true
            } else {
                reader.append(chunk)
            }
            while let message = try reader.next() {
                switch message {
                case .pong(let payload): sawPong = payload == Array("hi".utf8)
                case .text(let text):
                    let object = parseJSON(text)
                    if object["type"] as? String == "welcome" { welcome = object }
                default: break
                }
            }
        }
        #expect(sawPong)
        #expect(welcome?["role"] as? String == "driver")
    }

    // MARK: TLS (needs Generated/server.p12 from `make gen`)

    static let p12URL = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Generated/server.p12")

    @Test(.enabled(if: FileManager.default.fileExists(atPath: p12URL.path), "run `make gen` to create Generated/server.p12"))
    func tlsListener() async throws {
        let identity = try ServerIdentity.load(pkcs12: Self.p12URL, passphrase: "doublerobot")
        let der = try #require(identity.certificateDER)
        let (server, httpPort, httpsPort) = try await startServer(identity: identity)
        defer { Task { await server.stop() } }
        let port = try #require(httpsPort)
        let session = URLSession(configuration: .ephemeral, delegate: PinnedCertificate(der: der), delegateQueue: nil)

        let (health, _) = try await session.data(from: URL(string: "https://127.0.0.1:\(port)/healthz")!)
        #expect(String(decoding: health, as: UTF8.self) == "ok\n")

        // The plain port offers the certificate for manual trust.
        let (cert, certResponse) = try await URLSession.shared.data(from: URL(string: "http://127.0.0.1:\(httpPort)/cert")!)
        #expect(cert == der)
        #expect((certResponse as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Type") == "application/x-x509-ca-cert")

        let task = session.webSocketTask(with: URL(string: "wss://127.0.0.1:\(port)/ws")!)
        task.resume()
        try await task.send(.string(joinJSON(key: "tls")))
        let welcome = try await receive(task, type: "welcome")
        #expect(welcome["secure"] as? Bool == true)
        task.cancel(with: .normalClosure, reason: nil)
    }

    // MARK: Helpers

    private func receive(_ task: URLSessionWebSocketTask, type: String) async throws -> JSONObject {
        for _ in 0..<50 {
            if case .string(let text) = try await task.receive() {
                let object = parseJSON(text)
                if object["type"] as? String == type { return object }
            }
        }
        throw TimeoutError(description: "no \(type)")
    }

    /// Sends raw bytes and reads until the server closes.
    private func rawRequest(port: UInt16, _ request: String) async throws -> String {
        let connection = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!, using: .tcp)
        try await connection.startAndWaitReady(queue: DispatchQueue(label: "test.raw"))
        defer { connection.cancel() }
        try await connection.sendAsync(Data(request.utf8))
        var response = Data()
        while let chunk = try await connection.receiveChunk() { response += chunk }
        return String(decoding: response, as: UTF8.self)
    }
}

/// Trusts exactly one certificate.
final class PinnedCertificate: NSObject, URLSessionDelegate, Sendable {
    let der: Data

    init(der: Data) { self.der = der }

    func urlSession(
        _ session: URLSession, didReceive challenge: URLAuthenticationChallenge
    ) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
            let trust = challenge.protectionSpace.serverTrust,
            let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate],
            let leaf = chain.first, SecCertificateCopyData(leaf) as Data == der
        else { return (.cancelAuthenticationChallenge, nil) }
        return (.useCredential, URLCredential(trust: trust))
    }
}
