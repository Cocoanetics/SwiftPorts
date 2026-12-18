import Foundation

extension SSHSignature {
    /// `sshsig_sign_message` with an agent `signer` (`ssh-keygen -Y sign` against a key the
    /// agent holds): SHA-512 of `message` wrapped and signed by `keySource`, flags 0, so the
    /// private key never has to exist as a file.
    public init(
        signing message: Data, namespace: String, keySource: any SSHAgentKeySource, identity: SSHAgentIdentity
    ) async throws {
        publicKey = identity.publicKey
        self.namespace = namespace
        hashAlgorithm = "sha512"
        let signedData = try Self.signedData(message, namespace: namespace, hash: "sha512")
        signature = try await keySource.sign(signedData, with: identity, flags: 0).blob()
    }
}
