import Foundation

/// An HTTP/1.1 response. `serialized()` adds `Content-Length`, `Connection: close`,
/// `Cache-Control: no-store` and `X-Content-Type-Options: nosniff` unless already set.
public struct HTTPResponse: Sendable, Equatable {
    public var status: Int
    public var headers: [HTTPHeader]
    public var body: Data

    public init(status: Int, headers: [HTTPHeader] = [], body: Data = Data()) {
        self.status = status
        self.headers = headers
        self.body = body
    }

    /// A plain-text response, e.g. for errors and `/healthz`.
    public static func text(_ status: Int, _ text: String, headers: [HTTPHeader] = []) -> HTTPResponse {
        HTTPResponse(
            status: status,
            headers: [HTTPHeader("Content-Type", "text/plain; charset=utf-8")] + headers,
            body: Data(text.utf8)
        )
    }

    /// A response with the standard reason text as its body.
    public static func error(_ status: Int, headers: [HTTPHeader] = []) -> HTTPResponse {
        text(status, "\(status) \(reasonPhrase(status))\n", headers: headers)
    }

    public func header(_ name: String) -> String? {
        headers.first { $0.name.caseInsensitiveEquals(name) }?.value
    }

    /// Wire bytes. With `includeBody: false` (for `HEAD`) the headers still describe the body.
    public func serialized(includeBody: Bool = true) -> Data {
        var head = "HTTP/1.1 \(status) \(Self.reasonPhrase(status))\r\n"
        var all = headers
        func addDefault(_ name: String, _ value: String) {
            if !all.contains(where: { $0.name.caseInsensitiveEquals(name) }) { all.append(HTTPHeader(name, value)) }
        }
        addDefault("Content-Length", String(body.count))
        addDefault("Connection", "close")
        addDefault("Cache-Control", "no-store")
        addDefault("X-Content-Type-Options", "nosniff")
        for header in all { head += "\(header.name): \(header.value)\r\n" }
        head += "\r\n"
        var data = Data(head.utf8)
        if includeBody { data.append(body) }
        return data
    }

    public static func reasonPhrase(_ status: Int) -> String {
        switch status {
        case 101: "Switching Protocols"
        case 200: "OK"
        case 204: "No Content"
        case 301: "Moved Permanently"
        case 400: "Bad Request"
        case 403: "Forbidden"
        case 404: "Not Found"
        case 405: "Method Not Allowed"
        case 408: "Request Timeout"
        case 413: "Content Too Large"
        case 426: "Upgrade Required"
        case 431: "Request Header Fields Too Large"
        case 500: "Internal Server Error"
        case 503: "Service Unavailable"
        case 505: "HTTP Version Not Supported"
        default: "Status \(status)"
        }
    }
}
