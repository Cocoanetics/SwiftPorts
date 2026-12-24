#if !os(Windows)
import Foundation
import NIOCore
import NIOPosix

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#elseif canImport(Android)
import Android
#endif

/// A read-only `ssh-agent` (draft-miller-ssh-agent, OpenSSH `PROTOCOL.agent`) on a Unix domain
/// socket, serving `SSHExternalIdentity` keys to `ssh`, `ssh-add -L`,
/// `ssh-keygen -Y sign` and anything else that reads `SSH_AUTH_SOCK` / `IdentityAgent`.
///
/// The socket is made mode `0600` in a directory of mode `0700`: one that doesn't exist yet is
/// created (and removed by `stop()`), one that exists must belong to this user and be closed to
/// group and others. A stale socket at the path is replaced; a peer whose effective uid is
/// neither root nor this process's is disconnected unanswered, as `ssh-agent` does.
public final class SSHAgentServer: Sendable {
    /// The keys to serve, asked for on every request so the host can add and remove them.
    public typealias Identities = @Sendable () async throws -> [any SSHExternalIdentity]
    /// Hears of every signature request, signed or refused, before its reply goes out, so a host
    /// can log which process asked. A malformed one is not reported.
    public typealias SignatureObserver = @Sendable (SSHAgentSignatureRequest) async -> Void

    public let socketPath: String
    private let channel: Channel
    private let connections: SSHAgentConnections
    private let createdDirectory: String?

    private init(socketPath: String, channel: Channel, connections: SSHAgentConnections, createdDirectory: String?) {
        self.socketPath = socketPath
        self.channel = channel
        self.connections = connections
        self.createdDirectory = createdDirectory
    }

    /// Listens on `socketPath`. A connection that, while no request of it is being answered,
    /// doesn't deliver a complete request within `idleTimeout` is closed. `onSignature` is told
    /// of each signature request with the process ID its client had when the connection was
    /// accepted: `LOCAL_PEERPID` on Darwin, `SO_PEERCRED` on Linux and Android.
    public static func start(
        socketPath: String, idleTimeout: Duration = .seconds(30), identities: @escaping Identities,
        onSignature: SignatureObserver? = nil
    ) async throws -> SSHAgentServer {
        try await start(
            socketPath: socketPath, idleTimeout: idleTimeout, agentUID: getuid(), identities: identities,
            onSignature: onSignature)
    }

    /// `agentUID` is the uid peers must match; a test seam for the wrong-uid refusal.
    static func start(
        socketPath: String, idleTimeout: Duration, agentUID: uid_t, identities: @escaping Identities,
        onSignature: SignatureObserver? = nil
    ) async throws -> SSHAgentServer {
        let directory = (socketPath as NSString).deletingLastPathComponent
        let createdDirectory = try prepareDirectory(directory.isEmpty ? "." : directory)
        let connections = SSHAgentConnections()
        let responder = SSHAgentResponder(identities: identities, onSignature: onSignature)
        let timeout = TimeAmount(idleTimeout)
        let bootstrap = ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .serverChannelOption(.backlog, value: 128) // SSH_LISTEN_BACKLOG
            .childChannelInitializer { channel in
                SSHAgentPeerCredentials.effectiveUID(of: channel)
                    .and(SSHAgentPeerCredentials.processID(of: channel))
                    .flatMapThrowing { peer in
                        let (peerUID, peerPID) = peer
                        guard SSHAgentPeerCredentials.permits(peerUID: peerUID, agentUID: agentUID) else {
                            throw SSHAgentProtocolError.peerUIDMismatch
                        }
                        try channel.pipeline.syncOperations.addHandlers(
                            ByteToMessageHandler(SSHAgentMessageDecoder()),
                            SSHAgentConnectionHandler(responder: responder, idleTimeout: timeout, peerPID: peerPID))
                        connections.insert(channel)
                    }
            }
        do {
            let channel = try await bootstrap
                .bind(unixDomainSocketPath: socketPath, cleanupExistingSocketFile: true).get()
            guard chmod(socketPath, 0o600) == 0 else {
                let error = IOError(errnoCode: errno, reason: "chmod \(socketPath)")
                try? await channel.close()
                unlink(socketPath)
                throw error
            }
            return SSHAgentServer(
                socketPath: socketPath, channel: channel, connections: connections,
                createdDirectory: createdDirectory)
        } catch {
            if let createdDirectory { rmdir(createdDirectory) }
            throw error
        }
    }

    /// Stops listening, closes every connection, and removes the socket (and the directory, if
    /// `start` created it), as `ssh-agent`'s `cleanup_socket` does.
    public func stop() async {
        try? await channel.close()
        for connection in connections.closeAll() {
            try? await connection.close()
        }
        unlink(socketPath)
        if let createdDirectory { rmdir(createdDirectory) }
    }

    /// Returns the directory when it had to be created.
    private static func prepareDirectory(_ directory: String) throws -> String? {
        var info = stat()
        guard stat(directory, &info) == 0 else {
            guard errno == ENOENT else { throw IOError(errnoCode: errno, reason: "stat \(directory)") }
            guard mkdir(directory, 0o700) == 0 else { throw IOError(errnoCode: errno, reason: "mkdir \(directory)") }
            guard chmod(directory, 0o700) == 0 else {
                let error = IOError(errnoCode: errno, reason: "chmod \(directory)")
                rmdir(directory)
                throw error
            }
            return directory
        }
        guard info.st_mode & S_IFMT == S_IFDIR, info.st_uid == getuid(), info.st_mode & 0o077 == 0 else {
            throw SSHAgentError.insecureSocketDirectory(directory)
        }
        return nil
    }
}
#endif
