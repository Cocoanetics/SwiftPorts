#if !os(Windows)
import NIOCore

/// Frames `ssh-agent` requests (`PROTOCOL.agent` §3: uint32 length, then that many bytes) the
/// way `ssh-agent.c`'s `process_message` reads them: nothing happens until five bytes are
/// buffered, a length over `AGENT_MAX_LEN` (256 KiB) closes the connection, and so does an
/// empty message, which has no type byte.
struct SSHAgentMessageDecoder: ByteToMessageDecoder {
    typealias InboundOut = [UInt8]

    static let maximumLength = 256 * 1024

    mutating func decode(context: ChannelHandlerContext, buffer: inout ByteBuffer) throws -> DecodingState {
        guard buffer.readableBytes >= 5,
              let length = buffer.getInteger(at: buffer.readerIndex, as: UInt32.self) else {
            return .needMoreData
        }
        guard length <= Self.maximumLength else { throw SSHAgentProtocolError.messageTooLong }
        guard buffer.readableBytes >= 4 + Int(length) else { return .needMoreData }
        guard length > 0 else { throw SSHAgentProtocolError.messageIncomplete }
        buffer.moveReaderIndex(forwardBy: 4)
        let body = buffer.readBytes(length: Int(length)) ?? []
        context.fireChannelRead(wrapInboundOut(body))
        return .continue
    }

    mutating func decodeLast(
        context: ChannelHandlerContext, buffer: inout ByteBuffer, seenEOF: Bool
    ) throws -> DecodingState {
        try decode(context: context, buffer: &buffer)
    }
}
#endif
