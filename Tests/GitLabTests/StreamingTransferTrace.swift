import Foundation

/// One ordered clock for both sides of the loopback connection (#365).
final class StreamingTransferTrace: @unchecked Sendable {
    private let lock = NSLock()
    private let start = DispatchTime.now().uptimeNanoseconds
    private var events: [(UInt64, @Sendable () -> String)] = []

    func record(_ event: String) {
        lock.withLock {
            events.append((DispatchTime.now().uptimeNanoseconds - start, { event }))
        }
    }

    /// Defer formatting on the hot receive path until a report is requested.
    func recordData(delivered: Int, taskReceived: Int64, status: Int?) {
        lock.withLock {
            events.append((DispatchTime.now().uptimeNanoseconds - start, {
                "client cumulative callback bytes: \(delivered), task received: \(taskReceived), "
                    + "status: \(status ?? -1)"
            }))
        }
    }

    var report: String {
        lock.withLock { events.map { "\($0.0) ns: \($0.1())" }.joined(separator: "\n") }
    }
}
