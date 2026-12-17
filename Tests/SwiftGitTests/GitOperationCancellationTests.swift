import Foundation
import ForgeKit
import ShellKit
import Testing
import SwiftPortsTestSupport
@testable import SwiftGit

@Suite("Native operation cancellation", .serialized)
struct GitOperationCancellationTests {
    @Test("plain clients and repository operations cancel callbacks and finish native unwinding",
          arguments: [false, true], [false, true])
    func cancellation(operationBoundary: Bool, nativeError: Bool) async throws {
        let directory = TestTemporaryDirectory.root.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let shell = Shell(environment: Environment(variables: [
            "HOME": directory.path, "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_COUNT": "1",
            "GIT_CONFIG_KEY_0": "test.cancellation", "GIT_CONFIG_VALUE_0": "scoped"
        ], workingDirectory: directory.path))
        let started = DispatchSemaphore(value: 0)
        let blocked = AsyncStream<Void>.makeStream()
        let callbackUnwound = DispatchSemaphore(value: 0)
        let releaseNative = DispatchSemaphore(value: 0)
        let nativeEnded = DispatchSemaphore(value: 0)
        let driverEnded = DispatchSemaphore(value: 0)
        defer { blocked.continuation.finish() }

        let task = Task {
            defer { started.signal() }
            var calls = 0
            let body = {
                calls += 1
                #expect(calls == 1)
                let context = try GitFilterOperationContext.capture()
                defer { nativeEnded.signal() }
                #expect(throws: CancellationError.self) {
                    try BlockingBridge.runBlocking {
                        var iterator = blocked.stream.makeAsyncIterator()
                        started.signal()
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
        // The native body occupies a cooperative worker. Drive cancellation
        // from an OS thread so even a one-worker pool can finish the test.
        Thread.detachNewThread {
            started.wait()
            task.cancel()
            #expect(callbackUnwound.wait(timeout: .now() + 10) == .success)
            #expect(nativeEnded.wait(timeout: .now()) == .timedOut)
            // Release a regressed implementation as well, so a failed
            // assertion cannot strand the global isolation turn.
            blocked.continuation.finish()
            releaseNative.signal()
            driverEnded.signal()
        }
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(await Self.signalled(driverEnded))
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
        let started = DispatchSemaphore(value: 0)
        let blocked = AsyncStream<Void>.makeStream()
        let unwound = DispatchSemaphore(value: 0)
        let driverEnded = DispatchSemaphore(value: 0)
        defer { blocked.continuation.finish() }
        let task = Task {
            defer { started.signal() }
            return try await GitClient().isolatedGated {
                let context = try GitFilterOperationContext.capture()
                return try BlockingBridge.runBlocking {
                    // A plain OS-thread callback has no bridge TaskLocals. Its
                    // borrowed synchronous body still needs the outer token.
                    // Bridge from there so this nested native body does not
                    // occupy a cooperative worker needed by the test driver.
                    try await Self.withoutTaskLocals {
                        try await context.withLentClient(GitClient()) { client in
                            try await client.isolatedGated {
                                defer { unwound.signal() }
                                #expect(throws: CancellationError.self) {
                                    try BlockingBridge.runBlocking {
                                        var iterator = blocked.stream.makeAsyncIterator()
                                        started.signal()
                                        _ = await iterator.next()
                                        try Task.checkCancellation()
                                    }
                                }
                                if nativeError { throw GitFilterOperationContext.Failure.unsupportedOperation }
                                return 42
                            }
                        }
                    }
                }
            }
        }
        Thread.detachNewThread {
            started.wait()
            task.cancel()
            #expect(unwound.wait(timeout: .now() + 10) == .success)
            blocked.continuation.finish()
            driverEnded.signal()
        }
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(await Self.signalled(driverEnded))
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

    private static func withoutTaskLocals<T: Sendable>(
        _ body: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            Thread.detachNewThread {
                continuation.resume(with: Result { try BlockingBridge.runBlocking(body) })
            }
        }
    }
}
