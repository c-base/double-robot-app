import Foundation
import Testing
@testable import DoubleKit

@Suite struct HandshakeTests {
    private func upgradeRequest(origin: String? = nil, host: String = "192.168.1.50:8443", version: String = "13") -> HTTPRequest {
        var headers = [
            HTTPHeader("Host", host),
            HTTPHeader("Upgrade", "websocket"),
            HTTPHeader("Connection", "keep-alive, Upgrade"),
            HTTPHeader("Sec-WebSocket-Key", "dGhlIHNhbXBsZSBub25jZQ=="),
            HTTPHeader("Sec-WebSocket-Version", version),
        ]
        if let origin { headers.append(HTTPHeader("Origin", origin)) }
        return HTTPRequest(method: "GET", target: "/ws", headers: headers)
    }

    @Test func rfc6455AcceptVector() {
        #expect(WebSocketHandshake.accept(key: "dGhlIHNhbXBsZSBub25jZQ==") == "s3pPLMBiTxaQ9kYGzzhZRbK+xOo=")
    }

    @Test func responseContainsAccept() {
        let text = String(decoding: WebSocketHandshake.response(key: "dGhlIHNhbXBsZSBub25jZQ=="), as: UTF8.self)
        #expect(text.hasPrefix("HTTP/1.1 101 Switching Protocols\r\n"))
        #expect(text.contains("Sec-WebSocket-Accept: s3pPLMBiTxaQ9kYGzzhZRbK+xOo=\r\n"))
        #expect(!text.contains("Sec-WebSocket-Extensions"))
        #expect(text.hasSuffix("\r\n\r\n"))
    }

    @Test func validUpgradeReturnsKey() throws {
        let key = try WebSocketHandshake.validate(upgradeRequest(origin: "https://192.168.1.50:8443")).get()
        #expect(key == "dGhlIHNhbXBsZSBub25jZQ==")
    }

    @Test(arguments: [
        ("https://192.168.1.50:8443", "192.168.1.50:8443", true),
        ("http://192.168.1.50:8080", "192.168.1.50:8443", true),  // same host, other port
        ("https://LOCALHOST:8443", "localhost:8443", true),
        ("http://[::1]:8080", "[::1]:8080", true),
        ("https://evil.example", "192.168.1.50:8443", false),
        ("null", "192.168.1.50:8443", false),
        ("file://", "192.168.1.50:8443", false),
    ])
    func originCheck(origin: String, host: String, allowed: Bool) {
        #expect(WebSocketHandshake.originAllowed(upgradeRequest(origin: origin, host: host)) == allowed)
    }

    @Test func missingOriginIsAllowed() {
        #expect(WebSocketHandshake.originAllowed(upgradeRequest(origin: nil)))
    }

    @Test func crossOriginIsForbidden() {
        guard case .failure(let error) = WebSocketHandshake.validate(upgradeRequest(origin: "https://evil.example")) else {
            Issue.record("expected failure")
            return
        }
        #expect(error.response.status == 403)
    }

    @Test func wrongVersionIs426() {
        guard case .failure(let error) = WebSocketHandshake.validate(upgradeRequest(version: "8")) else {
            Issue.record("expected failure")
            return
        }
        #expect(error.response.status == 426)
        #expect(error.response.header("Sec-WebSocket-Version") == "13")
    }

    @Test func badKeyIs400() {
        var request = upgradeRequest()
        request.headers.removeAll { $0.name == "Sec-WebSocket-Key" }
        request.headers.append(HTTPHeader("Sec-WebSocket-Key", "short"))
        guard case .failure(let error) = WebSocketHandshake.validate(request) else {
            Issue.record("expected failure")
            return
        }
        #expect(error.response.status == 400)
    }
}
