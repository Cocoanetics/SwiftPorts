import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// A bounded token body reader. The lock protects all mutable state, including
/// cancellation before the continuation is installed; callbacks resume it once.
final class OCITokenDownload: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private typealias Reply = (Data, HTTPURLResponse)
    private struct State {
        var body = Data()
        var response: HTTPURLResponse?
        var continuation: CheckedContinuation<Reply, Error>?
        var result: Result<Reply, Error>?
    }

    private let lock = NSLock()
    private var state = State()
    private let redirects: OCIRedirectPolicy
    static let maximumBytes = 64 * 1024

    private init(redirects: OCIRedirectPolicy) { self.redirects = redirects }

    static func data(
        for request: URLRequest, session: URLSession, redirects: OCIRedirectPolicy
    ) async throws -> (Data, HTTPURLResponse) {
        let reader = OCITokenDownload(redirects: redirects)
        // FoundationNetworking dispatches plain data-task callbacks through
        // the session delegate, not URLSessionTask.delegate. Preserve the
        // caller's transport configuration without invalidating its session.
        let downloadSession = URLSession(configuration: session.configuration, delegate: reader, delegateQueue: nil)
        defer { downloadSession.invalidateAndCancel() }
        let task = downloadSession.dataTask(with: request)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let result: Result<Reply, Error>? = reader.lock.withLock {
                    if let result = reader.state.result { return result }
                    reader.state.continuation = continuation
                    return nil
                }
                if let result { continuation.resume(with: result) }
                else { task.resume() }
            }
        } onCancel: {
            reader.finish(.failure(CancellationError()), cancelling: task)
        }
    }

    func urlSession(
        _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        guard let http = response as? HTTPURLResponse else {
            finish(.failure(AttestationError("invalid registry response")), cancelling: dataTask)
            completionHandler(.cancel)
            return
        }
        lock.withLock { state.response = http }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let exceeded = lock.withLock {
            guard state.result == nil else { return false }
            guard data.count <= Self.maximumBytes - state.body.count else { return true }
            state.body.append(data)
            return false
        }
        if exceeded {
            finish(.failure(AttestationError("token response exceeds 65536 bytes")), cancelling: dataTask)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error { finish(.failure(error)); return }
        let result: Result<Reply, Error> = lock.withLock {
            guard let response = state.response else { return .failure(AttestationError("invalid registry response")) }
            return .success((state.body, response))
        }
        finish(result)
    }

    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        redirects.urlSession(session, task: task, willPerformHTTPRedirection: response, newRequest: request,
                             completionHandler: completionHandler)
    }

    private func finish(_ result: Result<Reply, Error>, cancelling task: URLSessionTask? = nil) {
        let continuation = lock.withLock {
            guard state.result == nil else { return nil as CheckedContinuation<Reply, Error>? }
            state.result = result
            state.body = Data()
            let continuation = state.continuation
            state.continuation = nil
            return continuation
        }
        task?.cancel()
        continuation?.resume(with: result)
    }
}
