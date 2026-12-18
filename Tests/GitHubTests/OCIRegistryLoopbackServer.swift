#if !os(Android)
import Foundation
import NIOCore
import NIOHTTP1
import NIOPosix

/// Real HTTP redirects exercise URLSession's delegate dispatch on every platform.
final class OCIRegistryLoopbackServer: Sendable {
    typealias Handler = @Sendable (HTTPRequestHead) -> (Int, [String: String], Data)
    let url: URL
    private let channel: Channel
    private let group: MultiThreadedEventLoopGroup

    private init(url: URL, channel: Channel, group: MultiThreadedEventLoopGroup) {
        self.url = url
        self.channel = channel
        self.group = group
    }

    static func withServer<T: Sendable>(
        handler: @escaping Handler, body: (OCIRegistryLoopbackServer) async throws -> T
    ) async throws -> T {
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let bootstrap = ServerBootstrap(group: group)
            .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .childChannelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    try channel.pipeline.syncOperations.configureHTTPServerPipeline()
                    try channel.pipeline.syncOperations.addHandler(OCIRegistryLoopbackHandler(handler: handler))
                }
            }
        #if os(Windows)
        _ = bootstrap.childChannelOption(ChannelOptions.maxMessagesPerRead, value: 1)
        #endif
        let channel: Channel
        do { channel = try await bootstrap.bind(host: "127.0.0.1", port: 0).get() }
        catch {
            try? await group.shutdownGracefully()
            throw error
        }
        let url = URL(string: "http://127.0.0.1:\(channel.localAddress!.port!)")!
        let server = OCIRegistryLoopbackServer(url: url, channel: channel, group: group)
        do {
            let result = try await body(server)
            await server.stop()
            return result
        } catch {
            await server.stop()
            throw error
        }
    }

    private func stop() async {
        try? await channel.close().get()
        try? await group.shutdownGracefully()
    }

    var localhostURL: URL {
        URL(string: "http://localhost:\(url.port!)")!
    }
}
#endif
