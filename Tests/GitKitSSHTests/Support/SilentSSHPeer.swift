import Foundation
import NIOCore
import NIOPosix

/// Accepts loopback TCP connections and never writes a byte — an SSH server whose handshake
/// stalls before its version banner. Signals each accepted and closed connection, so a test can
/// prove the client closed its socket.
final class SilentSSHPeer: @unchecked Sendable {
    let accepted = DispatchSemaphore(value: 0)
    let closed = DispatchSemaphore(value: 0)
    private let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
    private let lock = NSLock()
    private var listener: Channel?
    private var connections: [Channel] = []

    var port: Int {
        lock.withLock { listener?.localAddress?.port ?? 0 }
    }

    static func start() async throws -> SilentSSHPeer {
        let peer = SilentSSHPeer()
        let listener = try await ServerBootstrap(group: peer.group)
            .childChannelInitializer { channel in
                peer.lock.withLock { peer.connections.append(channel) }
                peer.accepted.signal()
                channel.closeFuture.whenComplete { _ in peer.closed.signal() }
                return channel.eventLoop.makeSucceededVoidFuture()
            }
            .bind(host: "127.0.0.1", port: 0).get()
        peer.lock.withLock { peer.listener = listener }
        return peer
    }

    /// Drops every accepted connection without blocking — the watchdog's way out.
    func dropConnections() {
        for connection in lock.withLock({ connections }) {
            connection.close(promise: nil)
        }
    }

    func shutdown() async throws {
        dropConnections()
        try await lock.withLock { listener }?.close().get()
        try await group.shutdownGracefully()
    }
}
