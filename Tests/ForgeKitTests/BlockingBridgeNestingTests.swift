// Issue #290: a bridged operation that itself reaches a synchronous callback which bridges again
// (an LFS pre-push whose remote-heads connect opens an in-process SSH channel) used to enqueue
// the inner task on the one bridge thread it was blocking, and hang forever.
import Foundation
import Testing
@testable import ForgeKit

struct BlockingBridgeNestingTests {
    @Test("native bodies use a dedicated bridge thread and retain task cancellation")
    func nativeExecution() async throws {
        let thread = try await BlockingBridge.runNative { Thread.current.name }
        #expect(thread == "BlockingBridge")
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await BlockingBridge.runNative {
                try Task.checkCancellation()
                return 1
            }
        }
        await #expect(throws: CancellationError.self) { try await task.value }
    }

    @Test("nested runBlocking returns", arguments: [2, 3])
    func nestedCallsReturn(depth: Int) throws {
        let result = try withThreadTimeout(seconds: 10) { try nested(depth: depth) }
        #expect(result == depth)
    }

    @Test("cancelling the outer operation unwinds a blocked inner one", arguments: [false, true])
    func cancellationUnwindsNestedCalls(scoped: Bool) throws {
        let cancellation = BlockingBridgeCancellation()
        let innerStarted = DispatchSemaphore(value: 0)
        let innerEnded = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            innerStarted.wait()
            cancellation.cancel()
        }
        _ = try withThreadTimeout(seconds: 10) {
            #expect(throws: CancellationError.self) {
                try BlockingBridgeCancellationScope.withValue(cancellation) {
                    let explicit = scoped ? nil : cancellation
                    return try BlockingBridge.runBlocking(cancellation: explicit) { () async throws -> Int in
                        defer { innerEnded.signal() }
                        return try BlockingBridge.runBlocking {
                            var iterator = AsyncStream<Void> { _ in }.makeAsyncIterator()
                            innerStarted.signal()
                            _ = await iterator.next()
                            try Task.checkCancellation()
                            return 1
                        }
                    }
                }
            }
        }
        #expect(innerEnded.wait(timeout: .now()) == .success)
    }
}

private func nested(depth: Int) throws -> Int {
    guard depth > 0 else { return 0 }
    return try BlockingBridge.runBlocking { try nested(depth: depth - 1) + 1 }
}

/// Runs `operation` on a plain OS thread so a deadlocked bridge fails the test instead of hanging it.
func withThreadTimeout<T: Sendable>(
    seconds: Double, _ operation: @escaping @Sendable () throws -> T
) throws -> T {
    let done = DispatchSemaphore(value: 0)
    let box = TimeoutResultBox<T>()
    Thread.detachNewThread {
        box.value = Result { try operation() }
        done.signal()
    }
    guard done.wait(timeout: .now() + seconds) == .success else {
        Issue.record("operation timed out after \(seconds)s")
        throw CancellationError()
    }
    return try box.value.get()
}

private final class TimeoutResultBox<T>: @unchecked Sendable {
    var value: Result<T, Error>!
}
