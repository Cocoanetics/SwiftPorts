import Foundation
import ForgeKit
import ShellKit
import Testing
@testable import SwiftGit

@Suite("Native operation cancellation", .serialized)
struct GitOperationCancellationTests {
    @Test("plain clients and repository operations cancel callbacks and finish native unwinding",
          arguments: [false, true], [false, true])
    func cancellation(operationBoundary: Bool, nativeError: Bool) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let shell = Shell(environment: Environment(variables: [
            "HOME": directory.path, "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_COUNT": "1",
            "GIT_CONFIG_KEY_0": "test.cancellation", "GIT_CONFIG_VALUE_0": "scoped"
        ], workingDirectory: directory.path))
        let started = AsyncStream<Void>.makeStream()
        let blocked = AsyncStream<Void>.makeStream()
        let callbackUnwound = DispatchSemaphore(value: 0)
        let releaseNative = DispatchSemaphore(value: 0)
        let nativeEnded = DispatchSemaphore(value: 0)
        defer { blocked.continuation.finish() }

        let task = Task {
            defer { started.continuation.finish() }
            var calls = 0
            let body = {
                calls += 1
                #expect(calls == 1)
                let context = try GitFilterOperationContext.capture()
                defer { nativeEnded.signal() }
                #expect(throws: CancellationError.self) {
                    try BlockingBridge.runBlocking {
                        var iterator = blocked.stream.makeAsyncIterator()
                        started.continuation.yield(())
                        _ = await iterator.next()
                        try Task.checkCancellation()
                    }
                }
                // The callback has unwound; the native operation still owns
                // its context and configuration until its body exits.
                callbackUnwound.signal()
                releaseNative.wait()
                #expect(try GitFilterOperationContext.capture() === context)
                #expect(Libgit2Sandboxing.shared.environment.commandLine.first?.name == "test.cancellation")
                if nativeError { throw GitFilterOperationContext.Failure.unsupportedOperation }
                return 42
            }
            if operationBoundary {
                return try await GitRepositoryOperation.run(credentials: nil, shell: shell) { _ in try body() }
            }
            return try await shell.withCurrent { try await GitClient().isolatedGated(body) }
        }
        var iterator = started.stream.makeAsyncIterator()
        let didStart = await iterator.next() != nil
        #expect(didStart)
        task.cancel()
        if didStart {
            #expect(await Self.signalled(callbackUnwound))
            #expect(await !Self.signalled(nativeEnded, timeout: .now()))
        }
        // Also release a regressed implementation, so a failed assertion does
        // not strand a native thread or the global isolation turn.
        blocked.continuation.finish()
        releaseNative.signal()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(await Self.signalled(nativeEnded, timeout: .now()))
        Libgit2Sandboxing.shared.withOptionsLock {
            #expect(Libgit2Sandboxing.shared.environment == .none)
        }
        // Revocation and turn release permit the next unrelated operation.
        let next = try await GitClient().isolatedGated { 7 }
        #expect(next == 7)
    }

    @Test("ordinary native errors keep their behavior", arguments: [false, true])
    func nativeFailure(operationBoundary: Bool) async throws {
        let body = { () throws -> Int in throw GitFilterOperationContext.Failure.unsupportedOperation }
        await #expect(throws: GitFilterOperationContext.Failure.unsupportedOperation) {
            if operationBoundary {
                return try await GitRepositoryOperation.run(credentials: nil, shell: Shell()) { _ in try body() }
            }
            return try await GitClient().isolatedGated(body)
        }
    }

    @Test("borrowed isolation scopes callbacks even without inherited task locals", arguments: [false, true])
    func borrowedCancellation(nativeError: Bool) async throws {
        let started = AsyncStream<Void>.makeStream()
        let blocked = AsyncStream<Void>.makeStream()
        let unwound = DispatchSemaphore(value: 0)
        defer { blocked.continuation.finish() }
        let task = Task {
            defer { started.continuation.finish() }
            return try await GitClient().isolatedGated {
                let context = try GitFilterOperationContext.capture()
                return try BlockingBridge.runBlocking {
                    // A detached callback has no bridge TaskLocals. Its
                    // borrowed synchronous body still needs the outer token.
                    try await Task.detached {
                        try await context.withLentClient(GitClient()) { client in
                            try await client.isolatedGated {
                                defer { unwound.signal() }
                                #expect(throws: CancellationError.self) {
                                    try BlockingBridge.runBlocking {
                                        var iterator = blocked.stream.makeAsyncIterator()
                                        started.continuation.yield(())
                                        _ = await iterator.next()
                                        try Task.checkCancellation()
                                    }
                                }
                                if nativeError { throw GitFilterOperationContext.Failure.unsupportedOperation }
                                return 42
                            }
                        }
                    }.value
                }
            }
        }
        var iterator = started.stream.makeAsyncIterator()
        if await iterator.next() != nil {
            task.cancel()
            #expect(await Self.signalled(unwound))
        } else {
            Issue.record("borrowed callback did not start")
        }
        blocked.continuation.finish()
        await #expect(throws: CancellationError.self) { try await task.value }
    }

    private static func signalled(
        _ semaphore: DispatchSemaphore, timeout: DispatchTime = .now() + 10
    ) async -> Bool {
        await withCheckedContinuation { continuation in
            Thread.detachNewThread {
                continuation.resume(returning: semaphore.wait(timeout: timeout) == .success)
            }
        }
    }
}
