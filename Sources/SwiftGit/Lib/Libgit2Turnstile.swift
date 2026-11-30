import Foundation

/// One libgit2 section at a time, for async callers, without blocking a
/// cooperative thread while they wait.
///
/// ``Libgit2Sandboxing`` serialises with an `NSLock`, held for the whole
/// synchronous run. Waiting for that lock blocks the waiter's thread, and
/// the waiters are Swift concurrency tasks: with enough git operations at
/// once, every cooperative thread waits on the lock. That is a deadlock
/// as soon as the run holding it needs the pool itself — as ``ShellSigner``
/// does, when the shell's process launcher (swift-subprocess) starts an
/// unstructured `Task` that the bridge's executor preference doesn't
/// reach. Taking a turn here first suspends the waiters instead, so the
/// lock is only ever taken uncontended and the pool stays free.
final class Libgit2Turnstile: @unchecked Sendable {
    static let shared = Libgit2Turnstile()

    private let lock = NSLock()
    private var busy = false
    private var waiting: [Waiter] = []

    private enum WaiterState {
        case registering
        case queued(CheckedContinuation<Void, any Error>)
        case granted
        case running
        case cancelled
        case finished
    }

    /// State and queue membership are protected by this turnstile's lock.
    private final class Waiter: @unchecked Sendable {
        var state = WaiterState.registering
    }

    /// Test latches run outside the lock. A grant latch runs before resuming
    /// the new owner, so tests can cancel precisely during handoff.
    struct Latches: Sendable {
        var beforeRegistration: (@Sendable () -> Void)?
        var queued: (@Sendable () -> Void)?
        var granted: (@Sendable () -> Void)?
    }

    private let latches: Latches

    /// Test latch for ``shared``, whose instance latches are fixed: runs, outside the lock, once
    /// a waiter registered from a task carrying this value has queued behind the running turn.
    @TaskLocal static var queuedLatch: (@Sendable () -> Void)?

    init(latches: Latches = Latches()) {
        self.latches = latches
    }

    /// Run `body` once it's this caller's turn, in arrival order.
    func run<T>(_ body: () throws -> T) async throws -> T {
        let waiter = Waiter()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (turn: CheckedContinuation<Void, any Error>) in
                latches.beforeRegistration?()
                register(waiter, turn: turn)
            }
            // A successful acquisition owns the turn even if cancellation
            // won just after the grant. Only this caller may pass it on.
            defer { pass(waiter) }
            try begin(waiter)
            return try body()
        } onCancel: {
            self.cancel(waiter)
        }
    }

    private func register(_ waiter: Waiter, turn: CheckedContinuation<Void, any Error>) {
        lock.lock()
        if case .cancelled = waiter.state {
            lock.unlock()
            turn.resume(throwing: CancellationError())
        } else if busy {
            waiter.state = .queued(turn)
            waiting.append(waiter)
            lock.unlock()
            latches.queued?()
            Self.queuedLatch?()
        } else {
            busy = true
            waiter.state = .granted
            lock.unlock()
            turn.resume()
        }
    }

    private func cancel(_ waiter: Waiter) {
        lock.lock()
        switch waiter.state {
        case .registering, .granted:
            waiter.state = .cancelled
            lock.unlock()
        case .queued(let turn):
            waiting.removeAll { $0 === waiter }
            waiter.state = .cancelled
            lock.unlock()
            turn.resume(throwing: CancellationError())
        case .running, .cancelled, .finished:
            // An active synchronous body keeps ownership until it returns.
            lock.unlock()
        }
    }

    private func begin(_ waiter: Waiter) throws {
        lock.lock()
        defer { lock.unlock() }
        if case .cancelled = waiter.state { throw CancellationError() }
        try Task.checkCancellation()
        waiter.state = .running
    }

    /// Hand the turn to the next caller, or free it.
    private func pass(_ waiter: Waiter) {
        lock.lock()
        waiter.state = .finished
        guard !waiting.isEmpty else {
            busy = false
            lock.unlock()
            return
        }
        let next = waiting.removeFirst()
        guard case .queued(let turn) = next.state else {
            preconditionFailure("only live waiters may remain queued")
        }
        next.state = .granted
        lock.unlock()
        latches.granted?()
        turn.resume()
    }
}
