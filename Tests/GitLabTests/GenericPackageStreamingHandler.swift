import Foundation
import NIOCore
import NIOHTTP1

/// Completes once with the number of payload bytes flushed (or 0 if none).
final class StreamingWriteFinish: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Int, Never>?
    private var stored: Int?

    func complete(_ value: Int) {
        let pending: CheckedContinuation<Int, Never>? = lock.withLock {
            guard stored == nil else { return nil }
            stored = value
            let continuation = self.continuation
            self.continuation = nil
            return continuation
        }
        pending?.resume(returning: value)
    }

    func value() async -> Int {
        await withCheckedContinuation { continuation in
            let early: Int? = lock.withLock {
                if let stored { return stored }
                self.continuation = continuation
                return nil
            }
            if let early { continuation.resume(returning: early) }
        }
    }
}

/// Writes `chunks` with HTTP/1.1 chunked encoding and no Content-Length.
final class GenericPackageStreamingHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = HTTPServerRequestPart
    typealias OutboundOut = HTTPServerResponsePart

    private let chunks: [Data]
    private let pauseAfterBytes: Int
    private let flushed: TestLockedBox<Int>
    private let finished: StreamingWriteFinish
    private var started = false
    private var stopped = false
    private var paused = false
    private var index = 0
    private var timeout: Scheduled<Void>?
    private var context: ChannelHandlerContext?

    init(
        chunks: [Data], pauseAfterBytes: Int, flushed: TestLockedBox<Int>, finished: StreamingWriteFinish
    ) {
        self.chunks = chunks
        self.pauseAfterBytes = pauseAfterBytes
        self.flushed = flushed
        self.finished = finished
    }

    func handlerAdded(context: ChannelHandlerContext) {
        self.context = context
    }

    func handlerRemoved(context: ChannelHandlerContext) {
        timeout?.cancel()
        self.context = nil
        finish()
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        switch unwrapInboundIn(data) {
        case .head, .body:
            break
        case .end:
            guard !started else { return }
            started = true
            var headers = HTTPHeaders()
            headers.replaceOrAdd(name: "Connection", value: "close")
            context.write(
                wrapOutboundOut(.head(HTTPResponseHead(version: .http1_1, status: .ok, headers: headers))),
                promise: nil)
            writeNext()
        }
    }

    func channelInactive(context: ChannelHandlerContext) {
        timeout?.cancel()
        finish()
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        timeout?.cancel()
        finish()
        context.close(promise: nil)
    }

    private func writeNext() {
        guard let context else { finish(); return }
        context.eventLoop.preconditionInEventLoop()
        guard !stopped else { return }
        guard context.channel.isActive else { finish(); return }
        if index >= chunks.count {
            let channel = context.channel
            let loop = context.eventLoop
            context.writeAndFlush(wrapOutboundOut(.end(nil))).whenComplete { [self] _ in
                loop.execute {
                    self.finish()
                    channel.close(promise: nil)
                }
            }
            return
        }
        let sent = flushed.withLock { $0 }
        if !paused, sent >= pauseAfterBytes {
            paused = true
            timeout = context.eventLoop.scheduleTask(in: .seconds(5)) { [self] in
                self.writeNext()
            }
            return
        }
        let chunk = chunks[index]
        index += 1
        var buffer = context.channel.allocator.buffer(capacity: chunk.count)
        buffer.writeBytes(chunk)
        let loop = context.eventLoop
        context.writeAndFlush(wrapOutboundOut(.body(.byteBuffer(buffer)))).whenComplete { [self] result in
            loop.execute {
                switch result {
                case .success:
                    self.flushed.withLock { $0 += chunk.count }
                    self.writeNext()
                case .failure:
                    self.finish()
                }
            }
        }
    }

    private func finish() {
        guard !stopped else { return }
        stopped = true
        timeout?.cancel()
        timeout = nil
        finished.complete(flushed.withLock { $0 })
    }
}
