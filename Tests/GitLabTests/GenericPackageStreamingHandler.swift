import Foundation
import NIOCore
import NIOHTTP1

/// Completes once with the number of payload bytes flushed (or 0 if none).
final class StreamingWriteFinish: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Int, Error>?
    private var result: Result<Int, Error>?

    func complete(_ value: Int) {
        resume(with: .success(value))
    }

    func fail(_ error: Error) {
        resume(with: .failure(error))
    }

    func cancel() {
        fail(CancellationError())
    }

    private func resume(with outcome: Result<Int, Error>) {
        let pending: CheckedContinuation<Int, Error>? = lock.withLock {
            guard result == nil else { return nil }
            result = outcome
            let continuation = self.continuation
            self.continuation = nil
            return continuation
        }
        pending?.resume(with: outcome)
    }

    func value() async throws -> Int {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let early: Result<Int, Error>? = lock.withLock {
                    if let result { return result }
                    if Task.isCancelled {
                        let cancelled: Result<Int, Error> = .failure(CancellationError())
                        result = cancelled
                        return cancelled
                    }
                    self.continuation = continuation
                    return nil
                }
                if let early { continuation.resume(with: early) }
            }
        } onCancel: {
            cancel()
        }
    }
}

/// Writes `chunks` with HTTP/1.1 chunked encoding and no Content-Length.
///
/// `reachedPause` completes once `pauseAfterBytes` are flushed; a connection
/// that ends on a failed write fails both it and `finished` with that error.
final class GenericPackageStreamingHandler: ChannelInboundHandler {
    typealias InboundIn = HTTPServerRequestPart
    typealias OutboundOut = HTTPServerResponsePart

    private let chunks: [Data]
    private let pauseAfterBytes: Int
    private let flushed: TestLockedBox<Int>
    private let reachedPause: StreamingWriteFinish
    private let finished: StreamingWriteFinish
    private var started = false
    private var stopped = false
    private var writePending = false
    private var index = 0
    private var context: ChannelHandlerContext?

    init(
        chunks: [Data], pauseAfterBytes: Int, flushed: TestLockedBox<Int>,
        reachedPause: StreamingWriteFinish, finished: StreamingWriteFinish
    ) {
        self.chunks = chunks
        self.pauseAfterBytes = pauseAfterBytes
        self.flushed = flushed
        self.reachedPause = reachedPause
        self.finished = finished
    }

    func handlerAdded(context: ChannelHandlerContext) {
        self.context = context
    }

    func handlerRemoved(context: ChannelHandlerContext) {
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
        finish()
    }

    private func writeNext() {
        guard let context else { finish(); return }
        context.eventLoop.preconditionInEventLoop()
        guard !stopped else { return }
        guard context.channel.isActive else { finish(); return }
        let bound = NIOLoopBound(self, eventLoop: context.eventLoop)
        if index >= chunks.count {
            writePending = true
            context.writeAndFlush(wrapOutboundOut(.end(nil))).whenComplete { result in
                bound.value.writePending = false
                switch result {
                case .success: bound.value.finishAndClose()
                case .failure(let error): bound.value.finish(error: error)
                }
            }
            return
        }
        let sent = flushed.withLock { $0 }
        if sent >= pauseAfterBytes {
            reachedPause.complete(sent)
            return
        }
        let chunk = chunks[index]
        index += 1
        var buffer = context.channel.allocator.buffer(capacity: chunk.count)
        buffer.writeBytes(chunk)
        let byteCount = chunk.count
        writePending = true
        context.writeAndFlush(wrapOutboundOut(.body(.byteBuffer(buffer)))).whenComplete { result in
            bound.value.didFlush(result, byteCount: byteCount)
        }
    }

    private func didFlush(_ result: Result<Void, Error>, byteCount: Int) {
        writePending = false
        switch result {
        case .success:
            flushed.withLock { $0 += byteCount }
            writeNext()
        case .failure(let error):
            finish(error: error)
        }
    }

    private func finishAndClose() {
        finish()
        context?.close(promise: nil)
    }

    private func finish(error: Error? = nil) {
        guard !stopped else { return }
        // NIO can fire channelInactive before failing the outstanding write.
        // Let that promise report the cause before completing a clean disconnect.
        guard error != nil || !writePending else { return }
        stopped = true
        if let error {
            reachedPause.fail(error)
            finished.fail(error)
        } else {
            let sent = flushed.withLock { $0 }
            reachedPause.complete(sent)
            finished.complete(sent)
        }
    }
}
