@preconcurrency import Crypto
import Foundation

/// An `SSHAgentKeySource` holding P-256 private keys in memory, for tests and throwaway agents.
public struct InMemorySSHAgentKeySource: SSHAgentKeySource {
    private let keys: [(identity: SSHAgentIdentity, key: P256.Signing.PrivateKey)]

    public init(keys: [(key: P256.Signing.PrivateKey, comment: String)]) {
        self.keys = keys.map { (SSHAgentIdentity(publicKey: $0.key.publicKey, comment: $0.comment), $0.key) }
    }

    public func identities() async throws -> [SSHAgentIdentity] {
        keys.map(\.identity)
    }

    public func sign(_ data: Data, with identity: SSHAgentIdentity, flags: UInt32) async throws -> SSHAgentSignature {
        guard let key = keys.first(where: { $0.identity.publicKey == identity.publicKey })?.key else {
            throw SSHAgentError.keyNotFound
        }
        return .raw(try key.signature(for: data).rawRepresentation)
    }
}
