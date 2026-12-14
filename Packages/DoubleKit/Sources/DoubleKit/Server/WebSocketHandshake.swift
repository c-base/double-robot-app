import CryptoKit
import Foundation

/// The server side of the RFC 6455 opening handshake.
public enum WebSocketHandshake {
    static let guid = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"

    /// `Sec-WebSocket-Accept` for a client's `Sec-WebSocket-Key`.
    public static func accept(key: String) -> String {
        Data(Insecure.SHA1.hash(data: Data((key + guid).utf8))).base64EncodedString()
    }

    /// Checks an upgrade request. Returns the client key, or the error response to send.
    /// Extensions and subprotocols are never negotiated, so compression is never on.
    public static func validate(_ request: HTTPRequest) -> Result<String, HTTPResponseError> {
        guard request.isWebSocketUpgrade, request.version == "HTTP/1.1" else {
            return .failure(HTTPResponseError(.error(426, headers: [
                HTTPHeader("Upgrade", "websocket"), HTTPHeader("Sec-WebSocket-Version", "13"),
            ])))
        }
        guard request.header("Sec-WebSocket-Version") == "13" else {
            return .failure(HTTPResponseError(.error(426, headers: [HTTPHeader("Sec-WebSocket-Version", "13")])))
        }
        guard let key = request.header("Sec-WebSocket-Key"), Data(base64Encoded: key)?.count == 16 else {
            return .failure(HTTPResponseError(.error(400)))
        }
        guard originAllowed(request) else { return .failure(HTTPResponseError(.error(403))) }
        return .success(key)
    }

    /// Blocks cross-site WebSocket hijacking: a browser `Origin` must name the same host as the
    /// `Host` header (ports may differ, so a page on :8080 may use :8443 and vice versa).
    /// Requests without `Origin` come from non-browser clients and are allowed; the access
    /// code still protects them.
    public static func originAllowed(_ request: HTTPRequest) -> Bool {
        guard let origin = request.header("Origin") else { return true }
        guard let host = request.header("Host"), let requestHost = hostname(fromHostHeader: host),
            let originURL = URL(string: origin), let scheme = originURL.scheme?.lowercased(),
            scheme == "http" || scheme == "https", let originHost = originURL.host
        else { return false }
        return normalize(originHost) == requestHost
    }

    /// The `101 Switching Protocols` response.
    public static func response(key: String) -> Data {
        Data(
            ("HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
                + "Sec-WebSocket-Accept: \(accept(key: key))\r\n\r\n").utf8)
    }

    /// `example.com:8443` → `example.com`; `[::1]:8443` → `::1`.
    static func hostname(fromHostHeader host: String) -> String? {
        let trimmed = host.trimmingASCIIWhitespace()
        guard !trimmed.isEmpty else { return nil }
        if trimmed.hasPrefix("[") {
            guard let close = trimmed.firstIndex(of: "]") else { return nil }
            return normalize(trimmed[trimmed.index(after: trimmed.startIndex)..<close])
        }
        if let colon = trimmed.firstIndex(of: ":") { return normalize(trimmed[..<colon]) }
        return normalize(trimmed)
    }

    private static func normalize(_ host: some StringProtocol) -> String {
        var h = host.lowercased()
        if h.hasPrefix("[") && h.hasSuffix("]") { h = String(h.dropFirst().dropLast()) }
        if h.hasSuffix(".") { h.removeLast() }
        return h
    }
}

/// Wraps an error response so it can travel in a `Result`.
public struct HTTPResponseError: Error, Sendable, Equatable {
    public var response: HTTPResponse
    public init(_ response: HTTPResponse) { self.response = response }
}
