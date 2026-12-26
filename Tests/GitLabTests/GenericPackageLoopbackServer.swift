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
    static func startStreaming(
        chunks: [Data], pauseAfterBytes: Int, flushed: TestLockedBox<Int>,
        reachedPause: StreamingWriteFinish = StreamingWriteFinish(), finished: StreamingWriteFinish,
        trace: StreamingTransferTrace? = nil, pipeliningAssistance: Bool = false,
        initialSendBufferBytes: CInt? = nil, reserveSendBuffer: Bool = true
    ) async throws -> GenericPackageLoopbackServer {
        // Reserve the entire prefix, including HTTP framing, before writing it.
        // NIO 2.106.1 throws WSAEWOULDBLOCK from send/WSASend and closes the
        // channel on Windows. Awaiting a flush alone does not provide back-pressure.
        var payload = 0
        var capacity = 1_024
        for chunk in chunks {
            capacity += chunk.count + 32
            payload += chunk.count
            if payload >= pauseAfterBytes { break }
        }
        let sendCapacity = CInt(capacity)
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let bootstrap = ServerBootstrap(group: group)
            .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .childChannelInitializer { channel in
                let initial = initialSendBufferBytes.map {
                    channel.setOption(ChannelOptions.socketOption(.so_sndbuf), value: $0)
                } ?? channel.eventLoop.makeSucceededVoidFuture()
                let reserved = initial.flatMap {
                    guard reserveSendBuffer else { return channel.eventLoop.makeSucceededVoidFuture() }
                    return channel.setOption(ChannelOptions.socketOption(.so_sndbuf), value: sendCapacity)
                    .flatMap { channel.getOption(ChannelOptions.socketOption(.so_sndbuf)) }
                    .flatMapThrowing { actualCapacity in
                        guard actualCapacity >= sendCapacity else {
                            throw StreamingSendBufferError(requested: sendCapacity, actual: actualCapacity)
                        }
                    }
                }
                return reserved.flatMapThrowing {
                    if let trace {
                        try channel.pipeline.syncOperations.addHandler(StreamingSocketTraceHandler(trace: trace))
                    }
                    try channel.pipeline.syncOperations.configureHTTPServerPipeline(
                        withPipeliningAssistance: pipeliningAssistance)
                    try channel.pipeline.syncOperations.addHandler(GenericPackageStreamingHandler(
                        chunks: chunks, pauseAfterBytes: pauseAfterBytes, flushed: flushed,
                        reachedPause: reachedPause, finished: finished, trace: trace))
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
