import Foundation
import NIOCore
import NIOHTTP1
import NIOPosix

/// A real HTTP server to test Foundation's redirect/challenge callbacks, without registry access.
final class GenericPackageLoopbackServer: Sendable {
    typealias Handler = @Sendable (HTTPRequestHead, Data) -> (Int, [String: String], Data)
    let url: URL
    private let channel: Channel
    private let group: MultiThreadedEventLoopGroup

    private init(url: URL, channel: Channel, group: MultiThreadedEventLoopGroup) {
        self.url = url
        self.channel = channel
        self.group = group
    }

    static func start(_ handler: @escaping Handler) async throws -> GenericPackageLoopbackServer {
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let bootstrap = ServerBootstrap(group: group)
            .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .childChannelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    try channel.pipeline.syncOperations.configureHTTPServerPipeline()
                    try channel.pipeline.syncOperations.addHandler(GenericPackageLoopbackHandler(handler: handler))
                }
            }
        return try await finish(bootstrap, group: group)
    }

    /// Chunked body with no Content-Length, so a bounded client must cancel from
    /// received bytes. After `pauseAfterBytes` the writer waits for disconnect
    /// before sending the rest, so a cancelled transfer cannot look like a full send.
    ///
    /// Keep `pauseAfterBytes` well under 64 KB, the default Windows send buffer:
    /// up to swift-nio 2.106.1 a full buffer (`WSAEWOULDBLOCK`) counts as a failed
    /// write there, so NIO closes the connection on a client that reads slowly (#365).
    static func startStreaming(
        chunks: [Data], pauseAfterBytes: Int, flushed: TestLockedBox<Int>,
        reachedPause: StreamingWriteFinish = StreamingWriteFinish(), finished: StreamingWriteFinish
    ) async throws -> GenericPackageLoopbackServer {
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let bootstrap = ServerBootstrap(group: group)
            .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .childChannelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    // Pipelining assistance stops reading while a response is under
                    // way, and would hide the client's disconnect until the next write.
                    try channel.pipeline.syncOperations.configureHTTPServerPipeline(
                        withPipeliningAssistance: false)
                    try channel.pipeline.syncOperations.addHandler(GenericPackageStreamingHandler(
                        chunks: chunks, pauseAfterBytes: pauseAfterBytes, flushed: flushed,
                        reachedPause: reachedPause, finished: finished))
                }
            }
        return try await finish(bootstrap, group: group)
    }

    private static func finish(
        _ bootstrap: ServerBootstrap, group: MultiThreadedEventLoopGroup
    ) async throws -> GenericPackageLoopbackServer {
        #if os(Windows)
        _ = bootstrap.childChannelOption(ChannelOptions.maxMessagesPerRead, value: 1)
        #endif
        do {
            let channel = try await bootstrap.bind(host: "127.0.0.1", port: 0).get()
            guard let port = channel.localAddress?.port,
                  let url = URL(string: "http://127.0.0.1:\(port)") else {
                try await channel.close().get()
                throw URLError(.badURL)
            }
            return GenericPackageLoopbackServer(url: url, channel: channel, group: group)
        } catch {
            try? await group.shutdownGracefully()
            throw error
        }
    }

    func stop() async {
        try? await channel.close().get()
        try? await group.shutdownGracefully()
    }
}
