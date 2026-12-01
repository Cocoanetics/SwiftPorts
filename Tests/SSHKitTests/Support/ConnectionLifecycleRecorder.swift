import Dispatch
import NIOCore

/// Signals when a server-side connection opens and closes, passing everything else through.
final class ConnectionLifecycleRecorder: ChannelInboundHandler, Sendable {
    typealias InboundIn = ByteBuffer

    private let opened: DispatchSemaphore
    private let closed: DispatchSemaphore

    init(opened: DispatchSemaphore, closed: DispatchSemaphore) {
        self.opened = opened
        self.closed = closed
    }

    func channelActive(context: ChannelHandlerContext) {
        self.opened.signal()
        context.fireChannelActive()
    }

    func channelInactive(context: ChannelHandlerContext) {
        self.closed.signal()
        context.fireChannelInactive()
    }
}
