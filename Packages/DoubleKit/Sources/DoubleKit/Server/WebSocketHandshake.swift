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
        guard hostAllowed(request), originAllowed(request) else { return .failure(HTTPResponseError(.error(403))) }
        return .success(key)
    }

    /// Blocks DNS rebinding: an attacker's name that resolves to the iPad would pass the origin
    /// check (Origin and Host both name the attacker), so the `Host` header must name the iPad
    /// the way people actually reach it: an IP literal (IPv4, or IPv6 in brackets), `localhost`,
    /// or a `.local` (Bonjour) name. The server applies this to every request, not just `/ws`.
    public static func hostAllowed(_ request: HTTPRequest) -> Bool {
        guard let header = request.header("Host") else { return false }
        let trimmed = String(header.trimmingASCIIWhitespace())
        guard let host = hostname(fromHostHeader: trimmed), !host.isEmpty else { return false }
        if trimmed.hasPrefix("[") { return isIPv6Literal(host) }
        return host == "localhost" || host.hasSuffix(".local") || isIPv4Literal(host)
    }

    /// Dotted-quad IPv4, e.g. `192.168.1.20`.
    static func isIPv4Literal(_ host: String) -> Bool {
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        return parts.count == 4 && parts.allSatisfy { part in
            (1...3).contains(part.count) && part.allSatisfy { $0.isASCII && $0.isNumber } && Int(part)! <= 255
        }
    }

    /// The text inside `[...]`: hex groups and colons, maybe an embedded IPv4 and a zone id.
    static func isIPv6Literal(_ host: String) -> Bool {
        let address = host.split(separator: "%", maxSplits: 1).first.map(String.init) ?? ""
        guard address.contains(":"), address.count <= 45 else { return false }
        return address.allSatisfy { $0 == ":" || $0 == "." || $0.isHexDigit }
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
