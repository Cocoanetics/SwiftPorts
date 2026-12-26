import Foundation
import NIOCore
import NIOHTTP1
import NIOPosix

/// HTTP over a plain NIO socket, without URLSession/Foundation/curl.
final class PlainStreamingClient: ChannelInboundHandler {
    typealias InboundIn = HTTPClientResponsePart
    private let trace: StreamingTransferTrace
    private let limit: Int
    private let finished: StreamingWriteFinish
    private var received = 0

    init(limit: Int, trace: StreamingTransferTrace, finished: StreamingWriteFinish) {
        self.limit = limit
        self.trace = trace
        self.finished = finished
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        switch unwrapInboundIn(data) {
        case .head(let head):
            trace.record("plain client response: \(head)")
        case .body(let buffer):
            received += buffer.readableBytes
            trace.record("plain client cumulative payload: \(received)")
            if received > limit {
                trace.record("plain client closes past limit")
                finished.complete(received)
                context.close(promise: nil)
            }
        case .end:
            trace.record("plain client response end")
            finished.complete(received)
        }
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        trace.record("plain client error: \(error)")
        finished.fail(error)
        context.close(promise: nil)
    }

    func channelInactive(context: ChannelHandlerContext) {
        trace.record("plain client inactive at \(received)")
        finished.complete(received)
        context.fireChannelInactive()
    }

    static func receive(from url: URL, limit: Int, trace: StreamingTransferTrace) async throws -> Int {
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let finished = StreamingWriteFinish()
        do {
            let channel = try await ClientBootstrap(group: group).channelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    try channel.pipeline.syncOperations.addHTTPClientHandlers()
                    try channel.pipeline.syncOperations.addHandler(
                        PlainStreamingClient(limit: limit, trace: trace, finished: finished))
                }
            }.connect(host: "127.0.0.1", port: url.port!).get()
            var head = HTTPRequestHead(version: .http1_1, method: .GET, uri: "/")
            head.headers.add(name: "Host", value: "127.0.0.1")
            // Flush the complete request together. A fast response can close the
            // channel before a late write callback; the receive result wins then.
            channel.write(HTTPClientRequestPart.head(head), promise: nil)
            channel.writeAndFlush(HTTPClientRequestPart.end(nil)).whenFailure { error in
                trace.record("plain client request write error: \(error)")
                finished.fail(error)
            }
            let count = try await finished.value()
            try? await channel.close().get()
            try await group.shutdownGracefully()
            return count
        } catch {
            try? await group.shutdownGracefully()
            throw error
        }
    }
}
