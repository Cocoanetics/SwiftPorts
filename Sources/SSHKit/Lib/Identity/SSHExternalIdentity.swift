@preconcurrency import Crypto
import Foundation

/// An `ecdsa-sha2-nistp256` identity whose private key SSHKit never holds: the host keeps it (a
/// Keychain `kSecClassKey` item signed with `SecKeyCreateSignature` and
/// `.ecdsaSignatureMessageX962SHA256`, say) and only signs on request. `SSHAgentServer` serves
/// these to OpenSSH, and `SSHSignature(signing:namespace:identity:)` makes SSHSIG with them.
public protocol SSHExternalIdentity: Sendable {
    var publicKey: P256.Signing.PublicKey { get }
    /// What `ssh-add -L` prints after the key.
    var comment: String { get }

    /// ECDSA over SHA-256 of `data` (RFC 5656 §6.2.1): `data` is the message, not a digest.
    func sign(_ data: Data) async throws -> SSHExternalSignature
}

extension SSHExternalIdentity {
    /// The key's wire blob (RFC 5656 §3.1).
    public var sshPublicKey: SSHPublicKey { SSHPublicKey(p256: publicKey) }
}
