import DoubleKit
import Foundation

/// The bundled self-signed identity (`Generated/server.p12`, made by `scripts/gen-cert.sh`).
enum TLSIdentity {
    static let passphrase = "doublerobot"

    static func loadBundled() throws -> ServerIdentity {
        guard let url = Bundle.main.url(forResource: "server", withExtension: "p12") else {
            throw TLSIdentityError.missing
        }
        return try ServerIdentity.load(pkcs12: url, passphrase: passphrase)
    }

    enum TLSIdentityError: Error, CustomStringConvertible {
        case missing
        var description: String { "server.p12 is not in the app bundle (run make gen)" }
    }
}
