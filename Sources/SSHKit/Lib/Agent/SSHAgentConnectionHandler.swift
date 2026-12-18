#if !os(Windows)
import NIOCore

/// Answers one client's requests in order, one at a time, as `ssh-agent` does. While no request
/// is being answered the connection must deliver its next complete request within
/// `idleTimeout`, or it is closed; an identity still signing (a Keychain prompt, say) is not
/// cut off. A framing error closes the connection, as `process_message` returning -1 does.
final class SSHAgentConnectionHandler: ChannelInboundHandler {
    typealias InboundIn = [UInt8]
    typealias OutboundOut = ByteBuffer

    private let responder: SSHAgentResponder
    private let idleTimeout: TimeAmount
    private var pending = CircularBuffer<[UInt8]>()
    private var answering = false
    private var timeout: Scheduled<Void>?

    init(responder: SSHAgentResponder, idleTimeout: TimeAmount) {
        self.responder = responder
        self.idleTimeout = idleTimeout
    }

    func handlerAdded(context: ChannelHandlerContext) {
        armTimeout(context: context)
    }

    func handlerRemoved(context: ChannelHandlerContext) {
        timeout?.cancel()
        timeout = nil
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        pending.append(unwrapInboundIn(data))
        answerNext(context: context)
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        context.close(promise: nil)
    }

    private func answerNext(context: ChannelHandlerContext) {
        guard !answering else { return }
        guard let request = pending.popFirst() else {
            armTimeout(context: context)
            return
        }
        timeout?.cancel()
        timeout = nil
        answering = true
        let responder = responder
        let eventLoop = context.eventLoop
        let bound = NIOLoopBound((self, context), eventLoop: eventLoop)
        Task {
            let reply = await responder.reply(to: request)
            eventLoop.execute {
                let (handler, context) = bound.value
                handler.send(reply, context: context)
            }
        }
    }

    private func send(_ reply: [UInt8], context: ChannelHandlerContext) {
        answering = false
        guard context.channel.isActive else { return }
        var buffer = context.channel.allocator.buffer(capacity: 4 + reply.count)
        buffer.writeInteger(UInt32(reply.count))
        buffer.writeBytes(reply)
        context.writeAndFlush(wrapOutboundOut(buffer), promise: nil)
        answerNext(context: context)
    }

    private func armTimeout(context: ChannelHandlerContext) {
        timeout?.cancel()
        let channel = context.channel
        timeout = context.eventLoop.scheduleTask(in: idleTimeout) {
            channel.close(promise: nil)
        }
    }
}
#endif
