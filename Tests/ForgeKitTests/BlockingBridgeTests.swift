import Foundation
import Testing
import SwiftPortsTestSupport
@testable import ForgeKit

struct BlockingBridgeTests {
    @Test("plain OS-thread callbacks inherit synchronous cancellation")
    func scopedCallback() throws {
        let cancellation = BlockingBridgeCancellation()
        let started = DispatchSemaphore(value: 0)
        let (stream, continuation) = AsyncStream<Void>.makeStream()
        defer { continuation.finish() }
        Thread.detachNewThread {
            started.wait()
            cancellation.cancel()
        }
        _ = try withThreadTimeout(seconds: 10) {
            BlockingBridgeCancellationScope.withValue(cancellation) {
                #expect(throws: CancellationError.self) {
                    try BlockingBridge.runBlocking {
                        var iterator = stream.makeAsyncIterator()
                        started.signal()
                        _ = await iterator.next()
                        try Task.checkCancellation()
                    }
                }
            }
        }
    }

    @Test("nested scopes inherit every token and restore on success or error", arguments: [false, true])
    func scopeRestoration(throwing: Bool) throws {
        try withThreadTimeout(seconds: 10) {
            let outer = BlockingBridgeCancellation()
            let inner = BlockingBridgeCancellation()
            try BlockingBridgeCancellationScope.withValue(outer) {
                let body = {
                    try BlockingBridgeCancellationScope.withValue(inner) {
                        inner.cancel()
                        #expect(throws: CancellationError.self) { try BlockingBridge.runBlocking { 1 } }
                        if throwing { throw CancellationError() }
                    }
                }
                if throwing {
                    #expect(throws: CancellationError.self, performing: body)
                } else {
                    try body()
                }
                // The cancelled inner token must have left the thread.
                let restored = try BlockingBridge.runBlocking { 2 }
                #expect(restored == 2)
                outer.cancel()
                // A fresh inner scope must still inherit the outer token.
                _ = BlockingBridgeCancellationScope.withValue(BlockingBridgeCancellation()) {
                    #expect(throws: CancellationError.self) { try BlockingBridge.runBlocking { 3 } }
                }
            }
            let restored = try BlockingBridge.runBlocking { 4 }
            #expect(restored == 4)
        }
    }

    @Test("a synchronous scope belongs only to its calling thread")
    func threadIsolation() throws {
        let cancellation = BlockingBridgeCancellation()
        cancellation.cancel()
        _ = try BlockingBridgeCancellationScope.withValue(cancellation) {
            let otherThread = try withThreadTimeout(seconds: 10) { try BlockingBridge.runBlocking { 7 } }
            #expect(otherThread == 7)
            #expect(throws: CancellationError.self) { try BlockingBridge.runBlocking { 8 } }
        }
    }

    @Test("cancellation racing task registration is never lost")
    func registrationRace() async throws {
        for _ in 0..<50 {
            let cancellation = BlockingBridgeCancellation()
            let start = DispatchSemaphore(value: 0)
            let cancelled = DispatchSemaphore(value: 0)
            let done = DispatchSemaphore(value: 0)
            let task = Task<Void, Never> {
                await withTaskCancellationHandler {
                    var iterator = AsyncStream<Void> { _ in }.makeAsyncIterator()
                    _ = await iterator.next()
                } onCancel: {
                    cancelled.signal()
                }
                done.signal()
            }
            Thread.detachNewThread {
                start.wait()
                cancellation.cancel()
            }
            start.signal()
            let registration = cancellation.register(task)
            defer { cancellation.unregister(registration) }
            // Suspend the test while waiting: blocking a cooperative worker
            // can prevent the registered task from starting on small pools.
            try #require(await Self.signalled(cancelled))
            try #require(await Self.signalled(done))
        }
    }

    private static func signalled(_ semaphore: DispatchSemaphore) async -> Bool {
        await withCheckedContinuation { continuation in
            Thread.detachNewThread {
                continuation.resume(returning: semaphore.wait(timeout: .now() + 10) == .success)
            }
        }
    }

    @Test("registration after cancellation cancels the task")
    func alreadyCancelledRegistration() async {
        let cancellation = BlockingBridgeCancellation()
        cancellation.cancel()
        let task = Task<Void, Never> {
            var iterator = AsyncStream<Void> { _ in }.makeAsyncIterator()
            _ = await iterator.next()
            #expect(Task.isCancelled)
        }
        let registration = cancellation.register(task)
        defer { cancellation.unregister(registration) }
        await task.value
    }

    @Test("cancellation disposes a successful resource result before throwing", arguments: [false, true])
    func resourceOwnership(cancel: Bool) throws {
        let directory = TestTemporaryDirectory.root.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("temporary")
        let cancellation = BlockingBridgeCancellation()
        let acquire: @Sendable () async throws -> URL = {
            try Data().write(to: file)
            // Deterministically cancel after acquiring the resource, before
            // the waiting caller can take ownership of the successful result.
            if cancel { cancellation.cancel() }
            return file
        }
        let discard: @Sendable (URL) -> Void = { try? FileManager.default.removeItem(at: $0) }
        if cancel {
            #expect(throws: CancellationError.self) {
                try BlockingBridgeCancellationScope.withValue(cancellation) {
                    try BlockingBridge.runBlocking(onDiscard: discard, acquire)
                }
            }
            #expect(!FileManager.default.fileExists(atPath: file.path))
        } else {
            let result = try BlockingBridgeCancellationScope.withValue(cancellation) {
                try BlockingBridge.runBlocking(onDiscard: discard, acquire)
            }
            #expect(result == file)
            #expect(FileManager.default.fileExists(atPath: file.path))
        }
    }
}
