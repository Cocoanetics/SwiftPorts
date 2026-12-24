#if !os(Windows)
import NIOCore

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#elseif canImport(Android)
import Android
#endif

/// Answers one client's requests in order, one at a time, as `ssh-agent` does. While no request
/// is being answered the connection must deliver its next complete request within
/// `idleTimeout`, or it is closed; an identity still signing (a Keychain prompt, say) is not
/// cut off. A framing error closes the connection, as `process_message` returning -1 does.
/// `peerPID` is the client's, read when the connection was accepted.
final class SSHAgentConnectionHandler: ChannelInboundHandler {
    typealias InboundIn = [UInt8]
    typealias OutboundOut = ByteBuffer

    private let responder: SSHAgentResponder
    private let idleTimeout: TimeAmount
    private let peerPID: pid_t?
    private var pending = CircularBuffer<[UInt8]>()
    private var answering = false
    private var timeout: Scheduled<Void>?

    init(responder: SSHAgentResponder, idleTimeout: TimeAmount, peerPID: pid_t?) {
        self.responder = responder
        self.idleTimeout = idleTimeout
        self.peerPID = peerPID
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
        let peerPID = peerPID
        let eventLoop = context.eventLoop
        let bound = NIOLoopBound((self, context), eventLoop: eventLoop)
        Task {
            let reply = await responder.reply(to: request, peerPID: peerPID)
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
