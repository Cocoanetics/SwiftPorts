#if !os(Windows)
import NIOCore

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#elseif canImport(Android)
import Android
#endif

/// `getpeereid(2)` for an accepted Unix-domain channel, the way OpenSSH's `getpeereid` and its
/// `openbsd-compat` fallback read it: `LOCAL_PEERCRED` on Darwin, `SO_PEERCRED` elsewhere.
enum SSHAgentPeerCredentials {
    /// `ssh-agent.c`'s `handle_socket_read`: root and the agent's own uid may connect.
    static func permits(peerUID: uid_t, agentUID: uid_t) -> Bool {
        peerUID == 0 || peerUID == agentUID
    }

    static func effectiveUID(of channel: Channel) -> EventLoopFuture<uid_t> {
        guard let provider = channel as? SocketOptionProvider else {
            return channel.eventLoop.makeFailedFuture(SSHAgentError.unsupportedPlatform)
        }
        #if canImport(Darwin)
        let credentials: EventLoopFuture<xucred> = provider.unsafeGetSocketOption(
            level: SocketOptionLevel(SOL_LOCAL), name: SocketOptionName(LOCAL_PEERCRED))
        return credentials.flatMapThrowing { credentials in
            guard credentials.cr_version == XUCRED_VERSION else { throw SSHAgentError.unsupportedPlatform }
            return credentials.cr_uid
        }
        #else
        let credentials: EventLoopFuture<LinuxPeerCredentials> = provider.unsafeGetSocketOption(
            level: SocketOptionLevel(SOL_SOCKET), name: SocketOptionName(SO_PEERCRED))
        return credentials.map(\.uid)
        #endif
    }

    #if !canImport(Darwin)
    /// `struct ucred` (`socket(7)`), spelled out because the C library modules only declare it
    /// under `_GNU_SOURCE`.
    private struct LinuxPeerCredentials: Sendable {
        var pid: pid_t
        var uid: uid_t
        var gid: gid_t
    }
    #endif
}
#endif
