import Foundation

/// Why an `SSHAgentServer` could not start.
public enum SSHAgentError: Error, Equatable, Sendable {
    /// The socket's directory exists but is not a directory of ours with mode `0700`.
    case insecureSocketDirectory(String)
    /// Unix domain socket peer credentials are unavailable on this platform.
    case unsupportedPlatform
}
