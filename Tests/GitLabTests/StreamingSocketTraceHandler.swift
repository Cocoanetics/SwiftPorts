import NIOCore

/// Installed before HTTP handlers so their closes and errors are visible too.
final class StreamingSocketTraceHandler: ChannelDuplexHandler {
    typealias InboundIn = ByteBuffer
    typealias OutboundIn = ByteBuffer
    private let trace: StreamingTransferTrace

    init(trace: StreamingTransferTrace) { self.trace = trace }

    func close(context: ChannelHandlerContext, mode: CloseMode, promise: EventLoopPromise<Void>?) {
        trace.record("server socket outbound close: \(mode)")
        context.close(mode: mode, promise: promise)
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        trace.record("server socket errorCaught: \(error)")
        context.fireErrorCaught(error)
    }

    func channelInactive(context: ChannelHandlerContext) {
        trace.record("server socket inactive")
        context.fireChannelInactive()
    }
}
