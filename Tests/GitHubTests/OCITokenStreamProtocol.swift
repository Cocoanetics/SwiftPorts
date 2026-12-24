#if !os(Android)
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// A paced response without Content-Length. Cancellation stops production.
/// A stream that `holdsOpen` never finishes after its body: only `stopLoading`
/// ends it, so no amount of runner load lets it complete before cancellation.
final class OCITokenStreamProtocol: URLProtocol {
    struct Progress {
        var emittedBytes = 0
        var stopped = false
    }
    struct Stream: Sendable {
        let status: Int
        let bytes: Int
        let progress: TestLockedBox<Progress>
        let onEnd: @Sendable () -> Void
        var holdsOpen = false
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
        Self.emit(stream, reference: TestLockedBox(self))
    }

    /// FoundationNetworking's URLProtocol cannot be Sendable. As in
    /// LFSTransferURLProtocol, serialize producer access through one locked
    /// reference, and transfer only that reference and immutable stream data.
    private static func emit(_ stream: Stream, reference: TestLockedBox<OCITokenStreamProtocol>) {
        let more = reference.withLock { loader in
            guard !loader.stopped.withLock({ $0 }) else { return false }
            let count = stream.progress.withLock { progress in
                let count = min(16 * 1024, stream.bytes - progress.emittedBytes)
                progress.emittedBytes += count
                return count
            }
            if count == 0 {
                guard !stream.holdsOpen else { return false }
                loader.client?.urlProtocolDidFinishLoading(loader)
                stream.onEnd()
                return false
            }
            loader.client?.urlProtocol(loader, didLoad: Data(repeating: 0x20, count: count))
            return true
        }
        if more {
            DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(5)) {
                emit(stream, reference: reference)
            }
        }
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
