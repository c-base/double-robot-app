import Foundation

/// One parsed HTTP/1.1 request head. Bodies aren't supported: the server only serves `GET`/`HEAD`
/// and the WebSocket upgrade, so anything after the blank line is returned as leftover bytes.
public struct HTTPRequest: Sendable, Equatable {
    public var method: String
    /// The request target exactly as sent, e.g. `/js/main.js?v=2`.
    public var target: String
    public var version: String
    /// Header fields in the order received. Names keep their original case.
    public var headers: [HTTPHeader]

    public init(method: String, target: String, version: String = "HTTP/1.1", headers: [HTTPHeader] = []) {
        self.method = method
        self.target = target
        self.version = version
        self.headers = headers
    }

    /// The target without its query string or fragment, still percent-encoded.
    public var path: String {
        var path = Substring(target)
        if let index = path.firstIndex(where: { $0 == "?" || $0 == "#" }) { path = path[..<index] }
        return String(path)
    }

    /// The first header with this name (case-insensitive), trimmed.
    public func header(_ name: String) -> String? {
        headers.first { $0.name.caseInsensitiveEquals(name) }?.value
    }

    /// `true` if a comma-separated header (such as `Connection`) contains `token`, case-insensitively.
    public func headerContainsToken(_ name: String, _ token: String) -> Bool {
        headers.contains { header in
            header.name.caseInsensitiveEquals(name)
                && header.value.split(separator: ",").contains {
                    $0.trimmingASCIIWhitespace().caseInsensitiveEquals(token)
                }
        }
    }

    /// `GET` with `Upgrade: websocket` and `Connection: Upgrade`.
    public var isWebSocketUpgrade: Bool {
        method == "GET" && headerContainsToken("Upgrade", "websocket") && headerContainsToken("Connection", "upgrade")
    }
}

public struct HTTPHeader: Sendable, Equatable {
    public var name: String
    public var value: String

    public init(_ name: String, _ value: String) {
        self.name = name
        self.value = value
    }
}

public enum HTTPParseError: Error, Sendable, Equatable {
    /// The request head exceeded `maxHeaderBytes` (431).
    case headersTooLarge
    /// Malformed request line or header (400).
    case malformed(String)
    /// Not HTTP/1.0 or HTTP/1.1 (505).
    case unsupportedVersion
}

/// Incremental parser for one request head. Feed it bytes as they arrive; it returns the request
/// and any bytes after the head (for a WebSocket upgrade, the first frames) once the blank line
/// has arrived. Pure value type: no I/O, no clock.
public struct HTTPRequestParser: Sendable {
    public let maxHeaderBytes: Int
    public let maxHeaderCount: Int
    private var buffer: [UInt8] = []
    /// Where to resume searching for the end of the head.
    private var scanFrom = 0

    public init(maxHeaderBytes: Int = 16_384, maxHeaderCount: Int = 64) {
        self.maxHeaderBytes = maxHeaderBytes
        self.maxHeaderCount = maxHeaderCount
    }

    /// Appends bytes. Returns `nil` until the head is complete, then the request and leftover bytes.
    public mutating func feed(_ bytes: some Sequence<UInt8>) throws(HTTPParseError) -> (request: HTTPRequest, leftover: [UInt8])? {
        buffer.append(contentsOf: bytes)
        // Find CRLF CRLF, resuming three bytes back so a terminator split across chunks is found.
        var index = max(scanFrom - 3, 0)
        while index + 3 < buffer.count {
            if buffer[index] == 13, buffer[index + 1] == 10, buffer[index + 2] == 13, buffer[index + 3] == 10 {
                let headEnd = index + 4
                guard headEnd <= maxHeaderBytes else { throw .headersTooLarge }
                let request = try Self.parseHead(buffer[..<index], maxHeaderCount: maxHeaderCount)
                let leftover = Array(buffer[headEnd...])
                buffer = []
                scanFrom = 0
                return (request, leftover)
            }
            index += 1
        }
        scanFrom = buffer.count
        guard buffer.count <= maxHeaderBytes else { throw .headersTooLarge }
        return nil
    }

    private static func parseHead(_ head: ArraySlice<UInt8>, maxHeaderCount: Int) throws(HTTPParseError) -> HTTPRequest {
        guard let text = String(bytes: head, encoding: .utf8) else { throw .malformed("not UTF-8") }
        var lines = text.split(separator: "\r\n", omittingEmptySubsequences: false)[...]
        guard let requestLine = lines.popFirst() else { throw .malformed("empty request") }
        let parts = requestLine.split(separator: " ", omittingEmptySubsequences: false)
        guard parts.count == 3, !parts[0].isEmpty, !parts[1].isEmpty else { throw .malformed("request line") }
        guard parts[0].allSatisfy({ $0.isASCII && $0.isUppercase }) else { throw .malformed("method") }
        let version = String(parts[2])
        guard version == "HTTP/1.1" || version == "HTTP/1.0" else { throw .unsupportedVersion }

        var headers: [HTTPHeader] = []
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { throw .malformed("header line") }
            let name = line[..<colon]
            guard !name.isEmpty, name.allSatisfy(Self.isTokenCharacter) else { throw .malformed("header name") }
            let value = line[line.index(after: colon)...].trimmingASCIIWhitespace()
            guard !value.contains(where: { $0 == "\r" || $0 == "\n" || $0 == "\0" }) else { throw .malformed("header value") }
            headers.append(HTTPHeader(String(name), String(value)))
            guard headers.count <= maxHeaderCount else { throw .malformed("too many headers") }
        }
        return HTTPRequest(method: String(parts[0]), target: String(parts[1]), version: version, headers: headers)
    }

    private static func isTokenCharacter(_ c: Character) -> Bool {
        guard c.isASCII, let ascii = c.asciiValue, ascii > 32, ascii < 127 else { return false }
        return !"()<>@,;:\\\"/[]?={} \t".contains(c)
    }
}

extension StringProtocol {
    func caseInsensitiveEquals(_ other: some StringProtocol) -> Bool {
        lowercased() == other.lowercased()
    }

    func trimmingASCIIWhitespace() -> Substring {
        var s = self[...]
        while let first = s.first, first == " " || first == "\t" { s = s.dropFirst() }
        while let last = s.last, last == " " || last == "\t" { s = s.dropLast() }
        return Substring(s)
    }
}
