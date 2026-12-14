import Foundation
import Network
import Security

/// A TLS server identity (certificate + private key) plus the certificate's DER bytes, which
/// the plain-HTTP port serves at `/cert`.
public struct ServerIdentity: @unchecked Sendable {
    // SecIdentity is an immutable CF object; sharing it across threads is safe.
    public let identity: SecIdentity
    public let certificateDER: Data?

    public init(identity: SecIdentity, certificateDER: Data? = nil) {
        self.identity = identity
        if let certificateDER {
            self.certificateDER = certificateDER
        } else {
            var certificate: SecCertificate?
            SecIdentityCopyCertificate(identity, &certificate)
            self.certificateDER = certificate.map { SecCertificateCopyData($0) as Data }
        }
    }

    /// Imports the first identity from PKCS#12 data. On macOS 15+ the import stays in memory
    /// (`kSecImportToMemoryOnly`), so the dev server and tests don't touch the login keychain.
    public static func load(pkcs12 data: Data, passphrase: String) throws -> ServerIdentity {
        var options: [String: Any] = [kSecImportExportPassphrase as String: passphrase]
        if #available(macOS 15, iOS 18, *) {
            options[kSecImportToMemoryOnly as String] = kCFBooleanTrue
        }
        var items: CFArray?
        let status = SecPKCS12Import(data as CFData, options as CFDictionary, &items)
        guard status == errSecSuccess else { throw ServerIdentityError.importFailed(status) }
        guard let first = (items as? [[String: Any]])?.first, let ref = first[kSecImportItemIdentity as String],
            CFGetTypeID(ref as CFTypeRef) == SecIdentityGetTypeID()
        else { throw ServerIdentityError.noIdentity }
        // The type ID check above makes this cast safe.
        let identity = ref as! SecIdentity
        return ServerIdentity(identity: identity)
    }

    public static func load(pkcs12 url: URL, passphrase: String) throws -> ServerIdentity {
        try load(pkcs12: Data(contentsOf: url), passphrase: passphrase)
    }
}

public enum ServerIdentityError: Error, Sendable, Equatable {
    case importFailed(OSStatus)
    case noIdentity
}

/// Network.framework parameters for the listeners.
public enum TLSParameters {
    /// TLS 1.2+ with the given identity, ALPN `http/1.1` only (a browser must never negotiate
    /// h2, which this server doesn't speak), TCP no-delay and keepalive.
    public static func secure(identity: ServerIdentity) -> NWParameters {
        let tls = NWProtocolTLS.Options()
        let options = tls.securityProtocolOptions
        if let secIdentity = sec_identity_create(identity.identity) {
            sec_protocol_options_set_local_identity(options, secIdentity)
        }
        sec_protocol_options_set_min_tls_protocol_version(options, .TLSv12)
        sec_protocol_options_add_tls_application_protocol(options, "http/1.1")
        let parameters = NWParameters(tls: tls, tcp: tcpOptions())
        configure(parameters)
        return parameters
    }

    /// Plain TCP with the same TCP options.
    public static func plain() -> NWParameters {
        let parameters = NWParameters(tls: nil, tcp: tcpOptions())
        configure(parameters)
        return parameters
    }

    private static func tcpOptions() -> NWProtocolTCP.Options {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 5
        tcp.keepaliveInterval = 2
        tcp.keepaliveCount = 3
        return tcp
    }

    private static func configure(_ parameters: NWParameters) {
        parameters.allowLocalEndpointReuse = true
        parameters.includePeerToPeer = false
    }
}
