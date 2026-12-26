import Foundation

/// One ordered clock for both sides of the loopback connection (#365).
final class StreamingTransferTrace: @unchecked Sendable {
    private let lock = NSLock()
    private let start = DispatchTime.now().uptimeNanoseconds
    private var events: [String] = []

    func record(_ event: String) {
        lock.withLock {
            events.append("\(DispatchTime.now().uptimeNanoseconds - start) ns: \(event)")
        }
    }

    var report: String { lock.withLock { events.joined(separator: "\n") } }
}
