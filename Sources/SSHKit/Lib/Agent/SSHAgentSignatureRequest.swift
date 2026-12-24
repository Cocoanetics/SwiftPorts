#if !os(Windows)
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#elseif canImport(Android)
import Android
#endif

/// One `SSH_AGENTC_SIGN_REQUEST` as `SSHAgentServer`'s `onSignature` hears of it: which key,
/// which process asked, and whether the agent signed. The data to be signed is not part of it,
/// so a log of these can't leak it.
public struct SSHAgentSignatureRequest: Sendable {
    public enum Result: Sendable {
        case signed
        /// Answered `SSH_AGENT_FAILURE`: the key isn't listed, or its identity failed to sign.
        case refused
    }

    /// `SHA256:` fingerprint of the key blob the client asked for: for a plain key, what
    /// `ssh-keygen -l` prints. The agent need not have that key.
    public let fingerprint: String
    /// The client's process ID, read when its connection was accepted; nil where the platform
    /// can't tell.
    public let peerPID: pid_t?
    public let result: Result
}
#endif
