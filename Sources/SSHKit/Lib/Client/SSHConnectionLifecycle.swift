import Foundation
import NIOCore

/// Admission for work on one SSH connection's event loop, shared by `SSHClient` and every
/// `SSHExecChannel` it opens.
///
/// Work scheduled onto a NIO event loop after its group has shut down is dropped: a promise it
/// would settle leaks (a debug-build trap), and a waiter it would resume hangs. That includes the
/// callback `EventLoopFuture.get()` registers, off the loop, when it starts waiting. So an
/// operation holds one admission from before it schedules anything until its wait has resumed,
/// and closing shuts the group down only once every admitted operation has drained. Closing the
/// connection first settles every admitted wait (pending channel creation, writes, requests and
/// the exit status all fail when it goes inactive), so draining is prompt.
final class SSHConnectionLifecycle: @unchecked Sendable {
    private let connection: Channel
    private let lock = NSLock()
    private var closing = false
    private var admitted = 0
    private var onDrained: [@Sendable () -> Void] = []

    /// Test seam: awaited between admitting an operation and registering its wait — the window
    /// a concurrent `close()` must not shut the event loop down in.
    @TaskLocal static var admittedLatch: (@Sendable () async -> Void)?

    init(connection: Channel) {
        self.connection = connection
    }

    /// Runs `start` — which schedules event-loop work and returns its future — and waits for that
    /// future, holding one admission throughout. Throws `ChannelError.ioOnClosedChannel` once
    /// closing has begun, without running `start`. Cancellation closes the connection, which
    /// settles the wait, and then surfaces as `CancellationError`.
    func perform<T: Sendable>(_ start: () throws -> EventLoopFuture<T>) async throws -> T {
        let future = try self.admit(start)
        defer { self.release() }
        await Self.admittedLatch?()
        do {
            // Admitted, so the loop outlives this teardown and the wait's own callback.
            return try await future.get(tearingDownOnCancel: { [connection] in connection.close(promise: nil) })
        } catch {
            if Task.isCancelled { throw CancellationError() }
            throw error
        }
    }

    /// Runs fire-and-forget event-loop work (`close(promise: nil)` and the like) unless closing
    /// has begun — in which case the closer already tears the connection down.
    func ifOpen(_ body: () -> Void) {
        self.lock.lock()
        defer { self.lock.unlock() }
        guard !self.closing else { return }
        body()
    }

    /// Marks the connection as closing; `false` if it already was. Admits nothing afterwards.
    func beginClose() -> Bool {
        self.lock.lock()
        defer { self.lock.unlock() }
        guard !self.closing else { return false }
        self.closing = true
        return true
    }

    /// After `beginClose()`: runs `body` once every admitted operation has resumed — at once if
    /// none is pending. Never blocks.
    func whenDrained(_ body: @escaping @Sendable () -> Void) {
        let drained = self.lock.withLock {
            if self.admitted == 0 { return true }
            self.onDrained.append(body)
            return false
        }
        if drained { body() }
    }

    /// `whenDrained`, awaited.
    func drained() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            self.whenDrained { continuation.resume() }
        }
    }

    private func admit<T>(_ start: () throws -> T) throws -> T {
        self.lock.lock()
        defer { self.lock.unlock() }
        guard !self.closing else { throw ChannelError.ioOnClosedChannel }
        let started = try start()
        self.admitted += 1
        return started
    }

    private func release() {
        let callbacks: [@Sendable () -> Void] = self.lock.withLock {
            self.admitted -= 1
            guard self.closing, self.admitted == 0 else { return [] }
            defer { self.onDrained = [] }
            return self.onDrained
        }
        for callback in callbacks { callback() }
    }
}
