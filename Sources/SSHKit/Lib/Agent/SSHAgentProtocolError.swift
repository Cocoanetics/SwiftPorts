#if !os(Windows)
/// A request that makes `ssh-agent` close the connection rather than answer it.
enum SSHAgentProtocolError: Error {
    case messageTooLong
    case messageIncomplete
    case peerUIDMismatch
}
#endif
