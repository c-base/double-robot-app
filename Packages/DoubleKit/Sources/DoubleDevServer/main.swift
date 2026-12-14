// double-dev-server: the real DoubleKit server on the Mac, with SimulatedRobot and no media
// (every `offer` gets `error media_unavailable`).
//
//   swift run double-dev-server --web <dir> [--port 8080] [--tls-port 8443 --p12 Generated/server.p12
//       [--p12-password doublerobot]] [--code 1234]

import DoubleKit
import Foundation

struct Options {
    var web: String?
    var port: UInt16 = 8080
    var tlsPort: UInt16?
    var p12: String?
    var p12Password = "doublerobot"
    var code: String?

    static let usage = """
        usage: double-dev-server --web <dir> [--port 8080] [--tls-port 8443 --p12 <file> [--p12-password doublerobot]] [--code 1234]
          --web           folder with index.html (default: none; only /ws, /healthz, /cert)
          --port          plain HTTP port (default 8080)
          --tls-port      HTTPS port; needs --p12
          --p12           PKCS#12 identity, e.g. Generated/server.p12
          --p12-password  default doublerobot
          --code          require this access code in join (default: no code)
        """

    static func parse(_ arguments: [String]) -> Options {
        var options = Options()
        var iterator = arguments.makeIterator()
        func value(_ flag: String) -> String {
            guard let value = iterator.next() else { fail("\(flag) needs a value") }
            return value
        }
        func port(_ flag: String) -> UInt16 {
            guard let port = UInt16(value(flag)) else { fail("\(flag) needs a port number") }
            return port
        }
        while let argument = iterator.next() {
            switch argument {
            case "--web": options.web = value(argument)
            case "--port": options.port = port(argument)
            case "--tls-port": options.tlsPort = port(argument)
            case "--p12": options.p12 = value(argument)
            case "--p12-password": options.p12Password = value(argument)
            case "--code": options.code = value(argument)
            case "-h", "--help":
                print(usage)
                exit(0)
            default: fail("unknown argument \(argument)")
            }
        }
        if options.tlsPort != nil && options.p12 == nil { fail("--tls-port needs --p12") }
        return options
    }

    static func fail(_ message: String) -> Never {
        FileHandle.standardError.write(Data("error: \(message)\n\(usage)\n".utf8))
        exit(2)
    }
}

/// IPv4 addresses of interfaces that are up and not loopback, for printing URLs.
func lanAddresses() -> [String] {
    var result: [String] = []
    var head: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&head) == 0, let first = head else { return [] }
    defer { freeifaddrs(head) }
    for pointer in sequence(first: first, next: { $0.pointee.ifa_next }) {
        let entry = pointer.pointee
        guard let address = entry.ifa_addr, address.pointee.sa_family == UInt8(AF_INET),
            entry.ifa_flags & UInt32(IFF_UP) != 0, entry.ifa_flags & UInt32(IFF_LOOPBACK) == 0
        else { continue }
        var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        if getnameinfo(address, socklen_t(address.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
            let length = host.firstIndex(of: 0) ?? host.count
            result.append(String(decoding: host[..<length].map { UInt8(bitPattern: $0) }, as: UTF8.self))
        }
    }
    return result
}

setvbuf(stdout, nil, _IOLBF, 0)  // show URLs and hub events immediately, even when piped
let options = Options.parse(Array(CommandLine.arguments.dropFirst()))

var identity: ServerIdentity?
if let p12 = options.p12 {
    do {
        identity = try ServerIdentity.load(pkcs12: URL(fileURLWithPath: p12), passphrase: options.p12Password)
    } catch {
        Options.fail("can't load \(p12): \(error)")
    }
}

var webRoot: URL?
if let web = options.web {
    let url = URL(fileURLWithPath: web, isDirectory: true)
    var isDirectory: ObjCBool = false
    guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), isDirectory.boolValue else {
        Options.fail("--web \(web) is not a folder")
    }
    webRoot = url
}

let robot: any RobotController = SimulatedRobot()
let hubConfig = HubConfig(
    requireCode: options.code != nil,
    accessCode: options.code ?? "",
    serverName: "\(DoubleKitInfo.serverName) (dev server)"
)
let server = DoubleServer(
    robot: robot,
    media: nil,
    configuration: DoubleServer.Configuration(
        webRoot: webRoot,
        httpPort: options.port,
        httpsPort: options.tlsPort,
        identity: identity,
        hub: hubConfig
    )
)

// Ctrl-C / SIGTERM: stop the robot and close clients, then exit.
signal(SIGINT, SIG_IGN)
signal(SIGTERM, SIG_IGN)
let signalSources = [SIGINT, SIGTERM].map { number in
    let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
    source.setEventHandler {
        Task {
            await server.stop()
            exit(0)
        }
    }
    source.resume()
    return source
}

let statuses = await server.start()
print("double-dev-server \(DoubleKitInfo.version): simulated robot, no media")
if webRoot == nil { print("  no --web folder: only /ws, /healthz and /cert are served") }
if let code = options.code { print("  access code: \(code)") }
var anyReady = false
for status in statuses {
    let scheme = status.listener.secure ? "https" : "http"
    guard let port = status.port else {
        print("  \(scheme) port \(status.listener.port): \(status.state) (retrying)")
        continue
    }
    anyReady = true
    for host in ["localhost"] + lanAddresses() {
        print("  \(scheme)://\(host):\(port)/")
    }
}
if !anyReady { print("  no listener is ready yet; retrying in the background") }

let hub = server.hub
Task {
    for await event in hub.events {
        switch event {
        case .clientsChanged(let clients):
            let list = clients.map { "\($0.id)\($0.role == .driver ? "*" : "")\($0.name.map { " (\($0))" } ?? "")" }
            print("[hub] clients: \(list.isEmpty ? "none" : list.joined(separator: ", "))")
        case .driverChanged(let driver, let reason):
            print("[hub] driver: \(driver.map { $0.id.rawValue } ?? "none") (\(reason.rawValue))")
        case .emergencyStop(let by):
            print("[hub] emergency stop by \(by?.rawValue ?? "app")")
        case .error(let message):
            print("[hub] error: \(message)")
        case .driveInput, .robotStatus:
            break
        }
    }
}

// Run until SIGINT/SIGTERM (the signal sources are globals, so they stay alive). The main queue
// is already drained by the async top-level code, so dispatchMain() must not be called here.
while true {
    try? await Task.sleep(for: .seconds(3600))
}
