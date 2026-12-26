import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import GitLab

/// Forwards callbacks unchanged to the real bounded transport while recording
/// what Foundation actually delivered, rather than what the server queued.
final class TracingBoundedResponseDelegate: NSObject, URLSessionDataDelegate, Sendable {
    let bounded: BoundedResponseDelegate
    private let trace: StreamingTransferTrace
    private let counted = TestLockedBox(0)

    init(limit: Int, trace: StreamingTransferTrace) {
        bounded = BoundedResponseDelegate(limit: limit)
        self.trace = trace
    }

    func urlSession(
        _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
        completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
    ) {
        trace.record("client response status: \((response as? HTTPURLResponse)?.statusCode ?? -1)")
        bounded.urlSession(session, dataTask: dataTask, didReceive: response, completionHandler: completionHandler)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let total = counted.withLock { $0 += data.count; return $0 }
        trace.recordData(
            delivered: total, taskReceived: dataTask.countOfBytesReceived,
            status: (dataTask.response as? HTTPURLResponse)?.statusCode)
        bounded.urlSession(session, dataTask: dataTask, didReceive: data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        trace.record(
            "client completion: \(String(describing: error)), task received: \(task.countOfBytesReceived), "
                + "status: \((task.response as? HTTPURLResponse)?.statusCode ?? -1)")
        bounded.urlSession(session, task: task, didCompleteWithError: error)
    }
}
