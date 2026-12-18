@preconcurrency import Crypto
import Foundation

/// An ECDSA P-256 signature as an `SSHExternalIdentity` produces it.
public enum SSHExternalSignature: Sendable {
    /// r‖s, 32 bytes each, as CryptoKit's `rawRepresentation`.
    case raw(Data)
    /// An X9.62 DER `Ecdsa-Sig-Value`, as `SecKeyCreateSignature` returns.
    case der(Data)

    /// The SSH signature blob (RFC 5656 §3.1.2): string `ecdsa-sha2-nistp256`, then string
    /// holding mpint r and mpint s.
    func blob() throws -> [UInt8] {
        let signature: P256.Signing.ECDSASignature
        switch self {
        case .raw(let data): signature = try P256.Signing.ECDSASignature(rawRepresentation: data)
        case .der(let data): signature = try P256.Signing.ECDSASignature(derRepresentation: data)
        }
        var writer = SSHWireWriter()
        writer.string("ecdsa-sha2-nistp256")
        writer.string(SSHPrivateKey.ecSignature(signature.rawRepresentation))
        return writer.bytes
    }
}
