import Foundation

/// Where an `SSHAgentServer` gets its keys. The private halves stay with the source: the server
/// only asks for the identities and for signatures, so a source backed by non-exportable keys
/// (a Keychain `kSecClassKey` item signed with `SecKeyCreateSignature` and
/// `.ecdsaSignatureMessageX962SHA256`) works without a key ever being written to a file.
public protocol SSHAgentKeySource: Sendable {
    /// The keys `SSH_AGENTC_REQUEST_IDENTITIES` answers with, in order.
    func identities() async throws -> [SSHAgentIdentity]

    /// Signs `data` with `identity`'s private key: ECDSA over SHA-256 of `data` (RFC 5656
    /// §6.2.1), so `data` is the message, not a digest. `flags` are the request's
    /// `SSH_AGENT_RSA_SHA2_*` bits, which `ssh-agent` ignores for ECDSA keys. A thrown error
    /// answers `SSH_AGENT_FAILURE`.
    func sign(_ data: Data, with identity: SSHAgentIdentity, flags: UInt32) async throws -> SSHAgentSignature
}
