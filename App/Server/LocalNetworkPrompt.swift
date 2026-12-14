import Darwin
import Foundation

/// Triggers the local network privacy alert at launch (TN3179), so it appears while someone is
/// holding the iPad rather than when the first browser connects. WebRTC's UDP needs the
/// permission; incoming TCP (the web server) doesn't. The simulator doesn't enforce it.
enum LocalNetworkPrompt {
    @MainActor private static var triggered = false

    @MainActor
    static func triggerOnce() {
        #if !targetEnvironment(simulator)
        guard !triggered else { return }
        triggered = true
        DispatchQueue.global(qos: .utility).async { sendProbes() }
        #endif
    }

    /// Sends one UDP datagram to the discard port (9) on each broadcast-capable interface's
    /// own IPv4 address and each link-local IPv6 address. Sending unicast UDP on the local
    /// network is what iOS gates on.
    private static func sendProbes() {
        let sock4 = socket(AF_INET, SOCK_DGRAM, 0)
        let sock6 = socket(AF_INET6, SOCK_DGRAM, 0)
        defer {
            if sock4 >= 0 { close(sock4) }
            if sock6 >= 0 { close(sock6) }
        }
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return }
        defer { freeifaddrs(head) }
        let message: [UInt8] = Array("!".utf8)
        for pointer in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let entry = pointer.pointee
            guard let address = entry.ifa_addr, entry.ifa_flags & UInt32(IFF_UP) != 0,
                  entry.ifa_flags & UInt32(IFF_LOOPBACK) == 0
            else { continue }
            switch Int32(address.pointee.sa_family) {
            case AF_INET where sock4 >= 0 && entry.ifa_flags & UInt32(IFF_BROADCAST) != 0:
                var sin = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
                sin.sin_port = in_port_t(9).bigEndian
                _ = withUnsafePointer(to: &sin) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        sendto(sock4, message, message.count, MSG_DONTWAIT, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
            case AF_INET6 where sock6 >= 0:
                var sin6 = address.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { $0.pointee }
                // Link-local only (fe80::/10).
                let bytes = withUnsafeBytes(of: sin6.sin6_addr) { Array($0) }
                guard bytes[0] == 0xFE, bytes[1] & 0xC0 == 0x80 else { continue }
                sin6.sin6_port = in_port_t(9).bigEndian
                _ = withUnsafePointer(to: &sin6) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        sendto(sock6, message, message.count, MSG_DONTWAIT, $0, socklen_t(MemoryLayout<sockaddr_in6>.size))
                    }
                }
            default:
                continue
            }
        }
    }
}
