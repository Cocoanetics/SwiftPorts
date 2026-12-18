@preconcurrency import Crypto
import Foundation

/// One key an `SSHAgentKeySource` offers: the public half and the comment
/// `SSH_AGENT_IDENTITIES_ANSWER` lists beside it (`PROTOCOL.agent` §3.4). Only
/// `ecdsa-sha2-nistp256` keys, the type a Keychain `kSecClassKey` item holds.
public struct SSHAgentIdentity: Sendable, Equatable {
    public let publicKey: SSHPublicKey
    public let comment: String

    public init(publicKey: P256.Signing.PublicKey, comment: String) {
        self.publicKey = SSHPublicKey(p256: publicKey)
        self.comment = comment
    }
}
