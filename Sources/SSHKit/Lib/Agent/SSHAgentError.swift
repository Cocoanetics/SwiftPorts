import Foundation

/// Why an `SSHAgentServer` could not start, or why a key source refused to sign.
public enum SSHAgentError: Error, Equatable, Sendable {
    /// The socket's directory exists but is not a directory of ours with mode `0700`.
    case insecureSocketDirectory(String)
    /// The key source holds no private key for the requested identity.
    case keyNotFound
    /// Unix domain socket peer credentials are unavailable on this platform.
    case unsupportedPlatform
}
