#if !os(Android)
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// A paced response without Content-Length. Cancellation stops production;
/// tests can distinguish stopping early from buffering until the stream ends.
final class OCITokenStreamProtocol: URLProtocol, @unchecked Sendable {
    struct Progress {
        var emittedBytes = 0
        var finished = false
        var stopped = false
    }
    struct Stream: Sendable {
        let status: Int
        let bytes: Int
        let progress: TestLockedBox<Progress>
        let onEnd: @Sendable () -> Void
    }

    static let nextStream = TestLockedBox<Stream?>(nil)
    private let active = TestLockedBox<Stream?>(nil)
    private let stopped = TestLockedBox(false)

    override static func canInit(with request: URLRequest) -> Bool { true }
    override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let stream = Self.nextStream.withLock({ $0 }) else { return }
        active.withLock { $0 = stream }
        let response = HTTPURLResponse(url: request.url!, statusCode: stream.status,
                                       httpVersion: "HTTP/1.1", headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        emit(stream)
    }

    private func emit(_ stream: Stream) {
        guard !stopped.withLock({ $0 }) else { return }
        let count = stream.progress.withLock { progress in
            let count = min(16 * 1024, stream.bytes - progress.emittedBytes)
            progress.emittedBytes += count
            if count == 0 { progress.finished = true }
            return count
        }
        if count == 0 {
            client?.urlProtocolDidFinishLoading(self)
            stream.onEnd()
            return
        }
        client?.urlProtocol(self, didLoad: Data(repeating: 0x20, count: count))
        DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(5)) { [self] in emit(stream) }
    }

    override func stopLoading() {
        stopped.withLock { $0 = true }
        if let stream = active.withLock({ $0 }) {
            stream.progress.withLock { $0.stopped = true }
            stream.onEnd()
        }
    }
}
#endif
