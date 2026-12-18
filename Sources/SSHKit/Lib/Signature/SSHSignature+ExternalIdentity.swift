import Foundation

extension SSHSignature {
    /// `sshsig_sign_message` with an agent `signer` (`ssh-keygen -Y sign` against a key the
    /// agent holds): SHA-512 of `message`, wrapped and signed by `identity`, so the private key
    /// never has to exist as a file.
    public init(signing message: Data, namespace: String, identity: any SSHExternalIdentity) async throws {
        publicKey = identity.sshPublicKey
        self.namespace = namespace
        hashAlgorithm = "sha512"
        let signedData = try Self.signedData(message, namespace: namespace, hash: "sha512")
        signature = try await identity.sign(signedData).blob()
    }
}
