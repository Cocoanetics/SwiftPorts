import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Hands out each task once it has started and never answers it, so a test
/// can make the delegate's calls itself, in the order it wants.
final class HeldURLProtocol: URLProtocol {
    private static let started = TestLockedBox<AsyncStream<URLSessionTask>.Continuation?>(nil)

    static func startedTasks() -> AsyncStream<URLSessionTask> {
        let (stream, continuation) = AsyncStream.makeStream(of: URLSessionTask.self)
        started.withLock { $0 = continuation }
        return stream
    }

    override static func canInit(with request: URLRequest) -> Bool { true }
    override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let task else { return }
        Self.started.withLock { _ = $0?.yield(task) }
    }

    override func stopLoading() {}
}
