import Foundation
import Testing
@testable import DoubleKit

@Suite struct HTTPRequestParserTests {
    @Test func parsesRequestAndReturnsLeftover() throws {
        var parser = HTTPRequestParser()
        let raw = "GET /ws?x=1 HTTP/1.1\r\nHost: localhost:8080\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n\r\n"
        let leftover: [UInt8] = [0x81, 0x85, 1, 2, 3]
        let (request, rest) = try #require(try parser.feed(Array(raw.utf8) + leftover))
        #expect(request.method == "GET")
        #expect(request.target == "/ws?x=1")
        #expect(request.path == "/ws")
        #expect(request.header("host") == "localhost:8080")
        #expect(request.isWebSocketUpgrade)
        #expect(rest == leftover)
    }

    @Test func incrementalByteByByte() throws {
        var parser = HTTPRequestParser()
        let raw = Array("GET /index.html HTTP/1.1\r\nHost: a\r\nX-Spaced:   value  \r\n\r\n".utf8)
        for byte in raw.dropLast() { #expect(try parser.feed([byte]) == nil) }
        let (request, rest) = try #require(try parser.feed([raw.last!]))
        #expect(request.path == "/index.html")
        #expect(request.header("x-spaced") == "value")
        #expect(rest.isEmpty)
    }

    @Test func headerLimit() {
        var parser = HTTPRequestParser(maxHeaderBytes: 64)
        let raw = "GET / HTTP/1.1\r\nX-Long: \(String(repeating: "a", count: 100))"
        #expect(throws: HTTPParseError.headersTooLarge) { try parser.feed(Array(raw.utf8)) }

        var complete = HTTPRequestParser(maxHeaderBytes: 64)
        let full = "GET / HTTP/1.1\r\nX-Long: \(String(repeating: "a", count: 60))\r\n\r\n"
        #expect(throws: HTTPParseError.headersTooLarge) { try complete.feed(Array(full.utf8)) }
    }

    @Test(arguments: [
        "GET\r\n\r\n",
        "GET / HTTP/1.1 extra\r\n\r\n",
        "get / HTTP/1.1\r\n\r\n",
        "GET / HTTP/1.1\r\nNoColon\r\n\r\n",
        "GET / HTTP/1.1\r\nBad Name: x\r\n\r\n",
    ])
    func malformed(raw: String) {
        var parser = HTTPRequestParser()
        #expect(throws: HTTPParseError.self) { try parser.feed(Array(raw.utf8)) }
    }

    @Test func unsupportedVersion() {
        var parser = HTTPRequestParser()
        #expect(throws: HTTPParseError.unsupportedVersion) { try parser.feed(Array("GET / HTTP/2.0\r\n\r\n".utf8)) }
    }

    @Test func connectionTokenMatching() throws {
        var parser = HTTPRequestParser()
        let raw = "GET /ws HTTP/1.1\r\nUpgrade: WebSocket\r\nConnection: keep-alive, Upgrade\r\n\r\n"
        let (request, _) = try #require(try parser.feed(Array(raw.utf8)))
        #expect(request.isWebSocketUpgrade)
    }

    @Test func responseSerialization() {
        let text = String(decoding: HTTPResponse.text(200, "ok\n").serialized(), as: UTF8.self)
        #expect(text.hasPrefix("HTTP/1.1 200 OK\r\n"))
        #expect(text.contains("Content-Length: 3\r\n"))
        #expect(text.contains("Connection: close\r\n"))
        #expect(text.contains("Cache-Control: no-store\r\n"))
        #expect(text.hasSuffix("\r\n\r\nok\n"))
        let head = String(decoding: HTTPResponse.text(200, "ok\n").serialized(includeBody: false), as: UTF8.self)
        #expect(head.hasSuffix("Content-Length: 3\r\nConnection: close\r\nCache-Control: no-store\r\nX-Content-Type-Options: nosniff\r\n\r\n"))
    }
}

@Suite struct StaticFilesTests {
    private func makeRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("doublekit-static-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root.appendingPathComponent("js"), withIntermediateDirectories: true)
        try Data("<h1>hi</h1>".utf8).write(to: root.appendingPathComponent("index.html"))
        try Data("export {}".utf8).write(to: root.appendingPathComponent("js/main.js"))
        try Data("secret".utf8).write(to: root.appendingPathComponent(".env"))
        try Data("outside".utf8).write(to: root.deletingLastPathComponent().appendingPathComponent("doublekit-outside.txt"))
        return root
    }

    @Test(arguments: [
        "/../doublekit-outside.txt",
        "/%2e%2e/doublekit-outside.txt",
        "/js/%2E%2E/%2E%2E/doublekit-outside.txt",
        "/js/..%2f..%2fdoublekit-outside.txt",
        "/..\\doublekit-outside.txt",
        "/.env",
        "/%2eenv",
        "/js/main.js%00.html",
        "relative",
    ])
    func traversalIsRejected(path: String) throws {
        let files = StaticFiles(root: try makeRoot())
        #expect(files.fileURL(forPath: path) == nil)
        #expect(files.response(for: HTTPRequest(method: "GET", target: path)).status == 404)
    }

    @Test func servesFilesWithMIMETypes() throws {
        let files = StaticFiles(root: try makeRoot())
        let index = files.response(for: HTTPRequest(method: "GET", target: "/"))
        #expect(index.status == 200)
        #expect(index.header("Content-Type") == "text/html; charset=utf-8")
        #expect(String(decoding: index.body, as: UTF8.self) == "<h1>hi</h1>")

        let script = files.response(for: HTTPRequest(method: "GET", target: "/js/main.js?v=3"))
        #expect(script.status == 200)
        #expect(script.header("Content-Type") == "text/javascript; charset=utf-8")

        #expect(files.response(for: HTTPRequest(method: "GET", target: "/missing.css")).status == 404)
        #expect(files.response(for: HTTPRequest(method: "POST", target: "/")).status == 405)
        #expect(files.response(for: HTTPRequest(method: "GET", target: "/js")).status == 404)  // no js/index.html
    }

    @Test func mimeMap() {
        #expect(StaticFiles.mimeType(forExtension: "js") == "text/javascript; charset=utf-8")
        #expect(StaticFiles.mimeType(forExtension: "mjs") == "text/javascript; charset=utf-8")
        #expect(StaticFiles.mimeType(forExtension: "css") == "text/css; charset=utf-8")
        #expect(StaticFiles.mimeType(forExtension: "svg") == "image/svg+xml")
        #expect(StaticFiles.mimeType(forExtension: "png") == "image/png")
        #expect(StaticFiles.mimeType(forExtension: "json") == "application/json")
        #expect(StaticFiles.mimeType(forExtension: "cer") == "application/x-x509-ca-cert")
        #expect(StaticFiles.mimeType(forExtension: "HTML") == "text/html; charset=utf-8")
    }

    @Test func symlinkOutOfRootIsRejected() throws {
        let root = try makeRoot()
        let outside = root.deletingLastPathComponent().appendingPathComponent("doublekit-outside.txt")
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("link.txt"), withDestinationURL: outside)
        #expect(StaticFiles(root: root).fileURL(forPath: "/link.txt") == nil)
    }
}
