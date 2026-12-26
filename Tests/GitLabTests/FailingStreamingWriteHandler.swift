import NIOCore
import NIOHTTP1

/// Reproduces NIO's Windows ordering without depending on socket buffer pressure.
final class FailingStreamingWriteHandler: ChannelOutboundHandler {
    typealias OutboundIn = HTTPServerResponsePart

    func write(context: ChannelHandlerContext, data: NIOAny, promise: EventLoopPromise<Void>?) {
        if case .body = unwrapOutboundIn(data) {
            context.fireChannelInactive()
            promise?.fail(ChannelError.operationUnsupported)
            context.close(promise: nil)
        } else {
            context.write(data, promise: promise)
        }
    }
}
