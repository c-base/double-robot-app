import Darwin
import Foundation
import Network

/// The iPad's IPv4 addresses, for the URLs on the idle screen.
enum NetworkInfo {
    struct Address: Sendable, Equatable, Hashable {
        var interface: String
        var ip: String
    }

    /// IPv4 addresses of interfaces that are up and aren't loopback. Wi-Fi (`en0`) first;
    /// link-local (169.254/16) last.
    static func ipv4Addresses() -> [Address] {
        var result: [Address] = []
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return [] }
        defer { freeifaddrs(head) }
        for pointer in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let entry = pointer.pointee
            guard let address = entry.ifa_addr, address.pointee.sa_family == UInt8(AF_INET),
                  entry.ifa_flags & UInt32(IFF_UP) != 0, entry.ifa_flags & UInt32(IFF_LOOPBACK) == 0
            else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(address, socklen_t(address.pointee.sa_len), &host, socklen_t(host.count), nil, 0,
                              NI_NUMERICHOST) == 0
            else { continue }
            let length = host.firstIndex(of: 0) ?? host.count
            let ip = String(decoding: host[..<length].map { UInt8(bitPattern: $0) }, as: UTF8.self)
            let name = String(cString: entry.ifa_name)
            let item = Address(interface: name, ip: ip)
            if !result.contains(item) { result.append(item) }
        }
        return result.sorted { rank($0) < rank($1) }
    }

    private static func rank(_ address: Address) -> Int {
        if address.ip.hasPrefix("169.254.") { return 3 }
        if address.interface == "en0" { return 0 }
        if address.interface.hasPrefix("en") { return 1 }
        return 2
    }
}

/// Calls `onChange` (on the main actor) whenever the network path changes.
@MainActor
final class NetworkWatcher {
    private let monitor = NWPathMonitor()

    init(onChange: @escaping @MainActor @Sendable () -> Void) {
        monitor.pathUpdateHandler = { @Sendable _ in
            Task { @MainActor in onChange() }
        }
        monitor.start(queue: DispatchQueue(label: "doublerobot.netwatch"))
    }

    deinit {
        monitor.cancel()
    }
}
