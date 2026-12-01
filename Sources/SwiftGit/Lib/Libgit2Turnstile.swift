import Foundation
import ForgeKit

/// Suspends callers whose libgit2 options differ from the active run's.
/// Matching snapshots share a turn, so a native network operation does not
/// hold up independent local reads. Once a caller is queued, new arrivals
/// queue behind it so the active group can drain. Handoffs preserve arrival
/// order, granting adjacent matching snapshots together.
/// A caller without a snapshot requests an exclusive turn.
final class Libgit2Turnstile: @unchecked Sendable {
    static let shared = Libgit2Turnstile()

    private let lock = NSLock()
    private var holders = 0
    private var snapshot: Libgit2Sandboxing.AppliedSnapshot?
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
        let snapshot: Libgit2Sandboxing.AppliedSnapshot?

        init(snapshot: Libgit2Sandboxing.AppliedSnapshot?) {
            self.snapshot = snapshot
        }
    }

    /// Test latches run outside the lock. A grant latch runs before resuming
    /// the new owner, so tests can cancel precisely during handoff; an
    /// admission latch does the same for a caller admitted at registration.
    struct Latches: Sendable {
        var beforeRegistration: (@Sendable () -> Void)?
        var queued: (@Sendable () -> Void)?
        var granted: (@Sendable () -> Void)?
        var admitted: (@Sendable () -> Void)?
    }

    private let latches: Latches

    /// Test latch for ``shared``, whose instance latches are fixed: runs, outside the lock, once
    /// a waiter registered from a task carrying this value has queued behind the running turn.
    @TaskLocal static var queuedLatch: (@Sendable () -> Void)?

    init(latches: Latches = Latches()) {
        self.latches = latches
    }

    /// Run `body` once its snapshot can be used without changing another run's.
    func run<T>(sharing snapshot: Libgit2Sandboxing.AppliedSnapshot? = nil,
                _ body: () throws -> T) async throws -> T {
        let waiter = Waiter(snapshot: snapshot)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (turn: CheckedContinuation<Void, any Error>) in
                latches.beforeRegistration?()
                register(waiter, turn: turn)
            }
            // A successful acquisition owns the turn even if cancellation
            // won just after the grant. Only this caller may pass it on.
            defer { pass(waiter) }
            try begin(waiter)
            return try await BlockingBridge.runNative(body)
        } onCancel: {
            self.cancel(waiter)
        }
    }

    private func register(_ waiter: Waiter, turn: CheckedContinuation<Void, any Error>) {
        lock.lock()
        if case .cancelled = waiter.state {
            lock.unlock()
            turn.resume(throwing: CancellationError())
        } else if !waiting.isEmpty || (holders > 0 && (snapshot != waiter.snapshot || snapshot == nil)) {
            waiter.state = .queued(turn)
            waiting.append(waiter)
            lock.unlock()
            latches.queued?()
            Self.queuedLatch?()
        } else {
            snapshot = waiter.snapshot
            holders += 1
            waiter.state = .granted
            lock.unlock()
            latches.admitted?()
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

    /// Restore exclusive admission only after the last matching holder leaves.
    private func pass(_ waiter: Waiter) {
        lock.lock()
        waiter.state = .finished
        holders -= 1
        guard holders == 0 else {
            lock.unlock()
            return
        }
        snapshot = nil
        var granted: [CheckedContinuation<Void, any Error>] = []
        while let next = waiting.first {
            if holders > 0 && (snapshot == nil || snapshot != next.snapshot) { break }
            waiting.removeFirst()
            guard case .queued(let turn) = next.state else {
                preconditionFailure("only live waiters may remain queued")
            }
            next.state = .granted
            snapshot = next.snapshot
            holders += 1
            granted.append(turn)
        }
        lock.unlock()
        for turn in granted {
            latches.granted?()
            turn.resume()
        }
    }
}
