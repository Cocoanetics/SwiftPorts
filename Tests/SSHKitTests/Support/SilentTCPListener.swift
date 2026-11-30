import Foundation
import NIOCore
import NIOPosix

/// Accepts loopback TCP connections and never writes a byte: an SSH peer whose handshake stalls
/// forever (no version banner). Counts accepted and closed connections, so a test can prove the
/// client really tore its socket down rather than merely stopped waiting.
final class SilentTCPListener: @unchecked Sendable {
    let accepted = DispatchSemaphore(value: 0)
    let closed = DispatchSemaphore(value: 0)
    private let group: EventLoopGroup
    private var channel: Channel?

    private init(group: EventLoopGroup) {
        self.group = group
    }

    var port: Int {
        self.channel?.localAddress?.port ?? 0
    }

    static func start() async throws -> SilentTCPListener {
        let listener = SilentTCPListener(group: MultiThreadedEventLoopGroup(numberOfThreads: 1))
        listener.channel = try await ServerBootstrap(group: listener.group)
            .childChannelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    try channel.pipeline.syncOperations.addHandler(
                        ConnectionLifecycleRecorder(opened: listener.accepted, closed: listener.closed))
                }
            }
            .bind(host: "127.0.0.1", port: 0).get()
        return listener
    }

    func shutdown() async throws {
        try await self.channel?.close().get()
        try await self.group.shutdownGracefully()
    }
}
