import Foundation
import NIOCore
import NIOPosix

/// Sends one GET and never reads the answer, so the server's writes have only
/// the socket buffers to go to.
final class StalledHTTPClient: Sendable {
    private let channel: Channel
    private let group: MultiThreadedEventLoopGroup

    private init(channel: Channel, group: MultiThreadedEventLoopGroup) {
        self.channel = channel
        self.group = group
    }

    static func connect(
        to url: URL, receiveBufferBytes: ChannelOptions.Types.SocketOption.Value = 64 * 1_024
    ) async throws -> StalledHTTPClient {
        guard let host = url.host, let port = url.port else { throw URLError(.badURL) }
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        do {
            let channel = try await ClientBootstrap(group: group)
                .channelOption(ChannelOptions.autoRead, value: false)
                .channelOption(ChannelOptions.socketOption(.so_rcvbuf), value: receiveBufferBytes)
                .connect(host: host, port: port).get()
            let request = "GET / HTTP/1.1\r\nHost: \(host)\r\n\r\n"
            try await channel.writeAndFlush(channel.allocator.buffer(string: request)).get()
            return StalledHTTPClient(channel: channel, group: group)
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
