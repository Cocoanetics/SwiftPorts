import Foundation
import Testing
@testable import SwiftGit

@Suite("Libgit2 turnstile", .serialized)
struct Libgit2TurnstileTests {
    @Test("a cancelled queued waiter returns before the holder and live waiters keep FIFO order")
    @available(macOS 15.0, iOS 18.0, tvOS 18.0, watchOS 11.0, *)
    func queuedCancellation() throws {
        let queued = Latch()
        let entered = Latch()
        let release = Latch()
        let bodies = Box<[Int]>([])
        let turnstile = Libgit2Turnstile(latches: .init(queued: { queued.signal() }))
        let holder = Job {
            try await turnstile.run {
                entered.signal()
                release.wait()
                return 0
            }
        }
        defer { release.signal() }
        entered.wait()
        let cancelled = Job { try await turnstile.run { bodies.withValue { $0.append(-1) }; return -1 } }
        queued.wait()
        let first = Job { try await turnstile.run { bodies.withValue { $0.append(1) }; return 1 } }
        queued.wait()
        let second = Job { try await turnstile.run { bodies.withValue { $0.append(2) }; return 2 } }
        queued.wait()

        cancelled.cancel()
        // The holder is still inside its synchronous body. A bare-continuation
        // queue cannot complete this join until release is signalled below.
        #expect(throws: CancellationError.self) { try cancelled.join().get() }
        #expect(bodies.withValue { $0.isEmpty })
        release.signal()
        #expect(try holder.join().get() == 0)
        #expect(try first.join().get() == 1)
        #expect(try second.join().get() == 2)
        #expect(bodies.withValue { $0 } == [1, 2])
        #expect(try Job { try await turnstile.run { 3 } }.join().get() == 3)
    }

    @Test("cancellation before registration never runs the body", arguments: [false, true])
    @available(macOS 15.0, iOS 18.0, tvOS 18.0, watchOS 11.0, *)
    func cancellationBeforeRegistration(preCancelled: Bool) throws {
        let reached = Latch()
        let release = Latch()
        let bodies = Box(0)
        let turnstile = Libgit2Turnstile(latches: .init(beforeRegistration: {
            if !preCancelled {
                reached.signal()
                release.wait()
            }
        }))
        let job = Job {
            if preCancelled {
                reached.signal()
                release.wait()
            }
            return try await turnstile.run { bodies.withValue { $0 += 1 }; return 1 }
        }
        defer { release.signal() }
        reached.wait()
        job.cancel()
        release.signal()
        #expect(throws: CancellationError.self) { try job.join().get() }
        #expect(bodies.withValue { $0 } == 0)
        // The latch also runs for this acquisition.
        release.signal()
        #expect(try Job { try await turnstile.run { 2 } }.join().get() == 2)
    }

    @Test("cancellation racing registration removes every waiter while the holder is blocked")
    @available(macOS 15.0, iOS 18.0, tvOS 18.0, watchOS 11.0, *)
    func cancellationRacesRegistration() throws {
        let registering = Latch()
        let entered = Latch()
        let release = Latch()
        let turnstile = Libgit2Turnstile(latches: .init(beforeRegistration: { registering.signal() }))
        let holder = Job {
            try await turnstile.run { entered.signal(); release.wait(); return 0 }
        }
        defer { release.signal() }
        entered.wait()
        registering.wait()
        for _ in 0..<100 {
            let waiter = Job {
                try await turnstile.run { Issue.record("cancelled waiter ran"); return 1 }
            }
            registering.wait()
            waiter.cancel()
            #expect(throws: CancellationError.self) { try waiter.join().get() }
        }
        release.signal()
        #expect(try holder.join().get() == 0)
        #expect(try Job { try await turnstile.run { 2 } }.join().get() == 2)
    }

    @Test("a cancelled grant passes ownership without running its body")
    @available(macOS 15.0, iOS 18.0, tvOS 18.0, watchOS 11.0, *)
    func cancellationDuringGrant() throws {
        let queued = Latch()
        let entered = Latch()
        let release = Latch()
        let granted = Latch()
        let resumeGrant = Latch()
        let bodies = Box<[Int]>([])
        let turnstile = Libgit2Turnstile(latches: .init(
            queued: { queued.signal() },
            granted: { granted.signal(); resumeGrant.wait() }))
        let holder = Job { try await turnstile.run { entered.signal(); release.wait(); return 0 } }
        defer { release.signal(); resumeGrant.signal(); resumeGrant.signal() }
        entered.wait()
        let cancelled = Job { try await turnstile.run { bodies.withValue { $0.append(-1) }; return -1 } }
        queued.wait()
        release.signal()
        granted.wait()
        // pass() has removed this waiter and committed its grant, but has
        // not resumed it. Cancellation must leave the pending owner intact.
        cancelled.cancel()
        let successor = Job { try await turnstile.run { bodies.withValue { $0.append(1) }; return 1 } }
        queued.wait()
        #expect(bodies.withValue { $0.isEmpty })
        resumeGrant.signal()
        granted.wait()
        resumeGrant.signal()
        #expect(throws: CancellationError.self) { try cancelled.join().get() }
        #expect(try holder.join().get() == 0)
        #expect(try successor.join().get() == 1)
        #expect(bodies.withValue { $0 } == [1])
        #expect(try Job { try await turnstile.run { 2 } }.join().get() == 2)
    }

    @Test("cancellation racing a grant never overlaps bodies or loses ownership")
    @available(macOS 15.0, iOS 18.0, tvOS 18.0, watchOS 11.0, *)
    func cancellationRacesGrant() throws {
        for _ in 0..<100 {
            let queued = Latch()
            let entered = Latch()
            let release = Latch()
            let active = Box(0)
            let turnstile = Libgit2Turnstile(latches: .init(queued: { queued.signal() }))
            let holder = Job {
                try await turnstile.run {
                    active.withValue { $0 += 1; #expect($0 == 1) }
                    entered.signal()
                    release.wait()
                    active.withValue { $0 -= 1 }
                    return 0
                }
            }
            defer { release.signal() }
            entered.wait()
            let waiter = Job {
                try await turnstile.run {
                    active.withValue { $0 += 1; #expect($0 == 1) }
                    active.withValue { $0 -= 1 }
                    return 1
                }
            }
            queued.wait()
            release.signal()
            waiter.cancel()
            let result = try waiter.join()
            switch result {
            case .success(let value): #expect(value == 1) // The body may have started before cancellation.
            case .failure(let error): #expect(error is CancellationError)
            }
            #expect(try holder.join().get() == 0)
            #expect(try Job { try await turnstile.run { active.withValue { $0 } } }.join().get() == 0)
        }
    }

    @Test("an active cancelled body keeps its turn, including when it throws", arguments: [false, true])
    @available(macOS 15.0, iOS 18.0, tvOS 18.0, watchOS 11.0, *)
    func activeBodyKeepsOwnership(throwing: Bool) throws {
        let queued = Latch()
        let entered = Latch()
        let release = Latch()
        let handoffs = Box(0)
        let turnstile = Libgit2Turnstile(latches: .init(
            queued: { queued.signal() }, granted: { handoffs.withValue { $0 += 1 } }))
        let holder = Job {
            try await turnstile.run {
                entered.signal()
                release.wait()
                if throwing { throw Failure.body }
                return 0
            }
        }
        defer { release.signal() }
        entered.wait()
        let successor = Job { try await turnstile.run { 1 } }
        queued.wait()
        holder.cancel()
        #expect(handoffs.withValue { $0 } == 0)
        release.signal()
        if throwing {
            #expect(throws: Failure.body) { try holder.join().get() }
        } else {
            #expect(try holder.join().get() == 0)
        }
        #expect(try successor.join().get() == 1)
        #expect(handoffs.withValue { $0 } == 1)
    }

    private enum Failure: Error { case body }

    private final class Latch: Sendable {
        private let semaphore = DispatchSemaphore(value: 0)
        func signal() { semaphore.signal() }
        func wait() { #expect(semaphore.wait(timeout: .now() + 30) == .success) }
    }

    private final class Box<Value>: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Value
        init(_ value: Value) { self.value = value }
        func withValue<T>(_ body: (inout Value) -> T) -> T {
            lock.lock()
            defer { lock.unlock() }
            return body(&value)
        }
    }

    /// Blocking test bodies and latches must not occupy the cooperative pool:
    /// these tests also run on single-core Android emulators.
    @available(macOS 15.0, iOS 18.0, tvOS 18.0, watchOS 11.0, *)
    private final class Executor: TaskExecutor {
        func enqueue(_ job: consuming ExecutorJob) {
            let job = UnownedJob(job)
            DispatchQueue.global().async { job.runSynchronously(on: self.asUnownedTaskExecutor()) }
        }
    }

    @available(macOS 15.0, iOS 18.0, tvOS 18.0, watchOS 11.0, *)
    private final class Job: Sendable {
        private let task: Task<Void, Never>
        private let result = Box<Result<Int, any Error>?>(nil)
        private let done = DispatchSemaphore(value: 0)

        init(_ operation: @escaping @Sendable () async throws -> Int) {
            let result = self.result
            let done = self.done
            task = Task(executorPreference: Executor()) {
                do {
                    let value = try await operation()
                    result.withValue { $0 = .success(value) }
                } catch {
                    result.withValue { $0 = .failure(error) }
                }
                done.signal()
            }
        }

        func cancel() { task.cancel() }

        func join() throws -> Result<Int, any Error> {
            try #require(done.wait(timeout: .now() + 10) == .success, "turnstile caller did not return")
            return try #require(result.withValue { $0 })
        }
    }
}
