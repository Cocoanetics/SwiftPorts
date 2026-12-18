@preconcurrency import Crypto
import Foundation

/// An `SSHExternalIdentity` over a P-256 key held in memory, for tests and throwaway agents.
public struct InMemorySSHExternalIdentity: SSHExternalIdentity {
    private let key: P256.Signing.PrivateKey
    public let comment: String

    public init(key: P256.Signing.PrivateKey, comment: String = "") {
        self.key = key
        self.comment = comment
    }

    public var publicKey: P256.Signing.PublicKey { key.publicKey }

    public func sign(_ data: Data) async throws -> SSHExternalSignature {
        .raw(try key.signature(for: data).rawRepresentation)
    }
}
