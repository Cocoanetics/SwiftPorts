import NIOCore
import NIOSSH

/// Accepts an exec or shell request and then does nothing: no output, no exit status, and — with
/// `autoRead` off — no reads, so the client's stdin window is never replenished and a large enough
/// write stays pending. A remote command stalled on both ends.
final class StalledExecHandler: ChannelInboundHandler {
    typealias InboundIn = SSHChannelData

    func handlerAdded(context: ChannelHandlerContext) {
        self.stopReading(context: context)
    }

    // A child channel copies its parent's `autoRead` while activating; switch it off again.
    func channelActive(context: ChannelHandlerContext) {
        self.stopReading(context: context)
        context.fireChannelActive()
    }

    private func stopReading(context: ChannelHandlerContext) {
        context.channel.setOption(ChannelOptions.autoRead, value: false).assumeIsolated().whenFailure { error in
            context.fireErrorCaught(error)
        }
    }
}
