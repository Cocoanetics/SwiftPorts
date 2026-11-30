import Foundation

/// Cancellation inherited by synchronous callbacks on the native operation's
/// calling thread. This scope must end before any suspension point.
package enum BlockingBridgeCancellationScope {
    private static let threadKey = "ForgeKit.blockingBridgeCancellations"

    static var current: [BlockingBridgeCancellation] {
        Thread.current.threadDictionary[threadKey] as? [BlockingBridgeCancellation] ?? []
    }

    package static func withValue<T>(
        _ cancellation: BlockingBridgeCancellation, _ body: () throws -> T
    ) rethrows -> T {
        let previous = Thread.current.threadDictionary[threadKey]
        Thread.current.threadDictionary[threadKey] = current + [cancellation]
        defer { Thread.current.threadDictionary[threadKey] = previous }
        return try body()
    }
}
