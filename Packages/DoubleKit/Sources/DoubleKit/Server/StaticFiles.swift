import Foundation

/// Serves files from one directory (the bundled `Web/` folder, or `WEB_ROOT` in Debug).
///
/// Paths are percent-decoded, then rejected if any segment is empty-after-decoding with a
/// slash, `.`/`..`, hidden (starts with `.`), or contains a backslash or NUL. The resolved
/// file (symlinks followed) must still be inside the root. `/` and directories map to
/// `index.html`.
public struct StaticFiles: Sendable {
    public let root: URL
    /// Largest file served, to keep a stray big file from being read into memory.
    public var maxFileBytes: Int

    public init(root: URL, maxFileBytes: Int = 16 << 20) {
        self.root = root.standardizedFileURL.resolvingSymlinksInPath()
        self.maxFileBytes = maxFileBytes
    }

    /// The decoded, validated path segments for a request path, or `nil` if the path is unsafe.
    /// `"/"` gives `[]`.
    public static func sanitize(_ path: String) -> [String]? {
        guard path.hasPrefix("/") else { return nil }
        // Decode the whole path at once so an encoded slash (%2F) can't hide a "..".
        guard let decoded = path.removingPercentEncoding else { return nil }
        var segments: [String] = []
        for segment in decoded.split(separator: "/", omittingEmptySubsequences: true) {
            if segment == "." || segment == ".." || segment.hasPrefix(".") { return nil }
            if segment.contains("\\") || segment.contains("\0") { return nil }
            segments.append(String(segment))
        }
        return segments
    }

    /// The file a request path maps to, or `nil` if it's unsafe, missing, or outside the root.
    public func fileURL(forPath path: String) -> URL? {
        guard let segments = Self.sanitize(path) else { return nil }
        var url = root
        for segment in segments { url.appendPathComponent(segment, isDirectory: false) }
        url = url.standardizedFileURL.resolvingSymlinksInPath()

        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else { return nil }
        if isDirectory.boolValue {
            url = url.appendingPathComponent("index.html", isDirectory: false).resolvingSymlinksInPath()
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), !isDirectory.boolValue
            else { return nil }
        }
        guard isInsideRoot(url) else { return nil }
        return url
    }

    /// `GET`/`HEAD` → 200 with the file, 404 if missing or unsafe; other methods → 405.
    public func response(for request: HTTPRequest) -> HTTPResponse {
        guard request.method == "GET" || request.method == "HEAD" else {
            return .error(405, headers: [HTTPHeader("Allow", "GET, HEAD")])
        }
        guard let url = fileURL(forPath: request.path) else { return .error(404) }
        guard let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize, size <= maxFileBytes,
            let data = try? Data(contentsOf: url)
        else { return .error(404) }
        return HTTPResponse(
            status: 200,
            headers: [HTTPHeader("Content-Type", Self.mimeType(forExtension: url.pathExtension))],
            body: data
        )
    }

    public static func mimeType(forExtension ext: String) -> String {
        switch ext.lowercased() {
        case "html", "htm": "text/html; charset=utf-8"
        case "js", "mjs": "text/javascript; charset=utf-8"
        case "css": "text/css; charset=utf-8"
        case "json", "map": "application/json"
        case "webmanifest": "application/manifest+json"
        case "svg": "image/svg+xml"
        case "png": "image/png"
        case "jpg", "jpeg": "image/jpeg"
        case "gif": "image/gif"
        case "webp": "image/webp"
        case "ico": "image/x-icon"
        case "txt": "text/plain; charset=utf-8"
        case "ttf": "font/ttf"
        case "woff2": "font/woff2"
        case "woff": "font/woff"
        case "wasm": "application/wasm"
        case "mp3": "audio/mpeg"
        case "wav": "audio/wav"
        case "cer", "crt", "der": "application/x-x509-ca-cert"
        default: "application/octet-stream"
        }
    }

    private func isInsideRoot(_ url: URL) -> Bool {
        let rootPath = root.path.hasSuffix("/") ? root.path : root.path + "/"
        return url.path.hasPrefix(rootPath)
    }
}
