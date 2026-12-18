import Foundation
import ShellKit
import Testing
import SwiftPortsTestSupport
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

}

extension Libgit2TurnstileTests {
    @Test("new matching arrivals cannot bypass queued snapshots or exclusive callers", arguments: [false, true])
    @available(macOS 15.0, iOS 18.0, tvOS 18.0, watchOS 11.0, *)
    func queuedCallersKeepPriority(exclusive: Bool) throws {
        let observed = Latch()
        let enteredInitial = Latch()
        let releaseInitial = Latch()
        let enteredHolder = Latch()
        let releaseHolder = Latch()
        let enteredIncompatible = Latch()
        let releaseIncompatible = Latch()
        let bodies = Box<[Int]>([])
        let turnstile = Libgit2Turnstile(latches: .init(queued: { observed.signal() }))
        let key = Libgit2Sandboxing.shared.snapshot(for: nil)
        let other = Libgit2Sandboxing.AppliedSnapshot(
            home: key.home, xdg: key.xdg, noHome: key.noHome, noXDG: key.noXDG,
            noSystem: !key.noSystem, sandboxed: key.sandboxed,
            allowsHostSystem: key.allowsHostSystem, hostSystemSearchPath: key.hostSystemSearchPath,
            environment: key.environment)
        let initial = Job {
            try await turnstile.run { enteredInitial.signal(); releaseInitial.wait(); return 0 }
        }
        defer { releaseInitial.signal(); releaseHolder.signal(); releaseIncompatible.signal() }
        enteredInitial.wait()
        let holder = Job {
            try await turnstile.run(sharing: key) { enteredHolder.signal(); releaseHolder.wait(); return 1 }
        }
        observed.wait()
        let incompatible = Job {
            try await turnstile.run(sharing: exclusive ? nil : other) {
                bodies.withValue { $0.append(2) }
                enteredIncompatible.signal()
                releaseIncompatible.wait()
                return 2
            }
        }
        observed.wait()
        let earlier = Job {
            try await turnstile.run(sharing: key) { bodies.withValue { $0.append(3) }; return 3 }
        }
        observed.wait()
        releaseInitial.signal()
        enteredHolder.wait()
        let newcomer = Job {
            try await turnstile.run(sharing: key) {
                bodies.withValue { $0.append(4) }
                // Observe a regressed immediate admission too, so failure
                // does not depend on a timeout waiting for the queue latch.
                observed.signal()
                return 4
            }
        }
        observed.wait()
        #expect(bodies.withValue { $0.isEmpty })
        releaseHolder.signal()
        enteredIncompatible.wait()
        #expect(bodies.withValue { $0 } == [2])
        releaseIncompatible.signal()
        #expect(try initial.join().get() == 0)
        #expect(try holder.join().get() == 1)
        #expect(try incompatible.join().get() == 2)
        #expect(try earlier.join().get() == 3)
        #expect(try newcomer.join().get() == 4)
        // Matching waiters are granted together; their bodies may start in
        // either order, but both must follow the incompatible operation.
        #expect(bodies.withValue { $0.first } == 2)
        #expect(bodies.withValue { Set($0.dropFirst()) } == [3, 4])
    }

    @Test("cancelling the final queued caller reopens matching admission")
    @available(macOS 15.0, iOS 18.0, tvOS 18.0, watchOS 11.0, *)
    func cancelledQueueReopensSharing() throws {
        let queued = Latch()
        let entered = Latch()
        let release = Latch()
        let key = Libgit2Sandboxing.shared.snapshot(for: nil)
        let turnstile = Libgit2Turnstile(latches: .init(queued: { queued.signal() }))
        let holder = Job {
            try await turnstile.run(sharing: key) { entered.signal(); release.wait(); return 0 }
        }
        defer { release.signal() }
        entered.wait()
        let incompatible = Job { try await turnstile.run { 1 } }
        queued.wait()
        incompatible.cancel()
        #expect(throws: CancellationError.self) { try incompatible.join().get() }
        let compatible = Job { try await turnstile.run(sharing: key) { 2 } }
        #expect(try compatible.join().get() == 2)
        release.signal()
        #expect(try holder.join().get() == 0)
    }

    @Test("a matching caller cancelled before sharing the active turn never runs and releases it",
          arguments: [false, true])
    @available(macOS 15.0, iOS 18.0, tvOS 18.0, watchOS 11.0, *)
    func sharedAdmissionCancellation(atAdmission: Bool) throws {
        let queued = Latch()
        let entered = Latch()
        let release = Latch()
        let reached = Latch()
        let resume = Latch()
        let armed = Box(false)
        let bodies = Box(0)
        let key = Libgit2Sandboxing.shared.snapshot(for: nil)
        let pause: @Sendable () -> Void = {
            guard armed.withValue({ $0 }) else { return }
            reached.signal()
            resume.wait()
        }
        let turnstile = Libgit2Turnstile(latches: .init(
            beforeRegistration: atAdmission ? nil : pause,
            queued: { queued.signal() },
            admitted: atAdmission ? pause : nil))
        let holder = Job {
            try await turnstile.run(sharing: key) { entered.signal(); release.wait(); return 0 }
        }
        defer { release.signal(); resume.signal() }
        entered.wait()
        armed.withValue { $0 = true }
        let cancelled = Job {
            try await turnstile.run(sharing: key) { bodies.withValue { $0 += 1 }; return 1 }
        }
        // Either before registering, or admitted beside the holder but not yet
        // resumed: the matching snapshot takes no queue position in between.
        reached.wait()
        armed.withValue { $0 = false }
        cancelled.cancel()
        resume.signal()
        #expect(throws: CancellationError.self) { try cancelled.join().get() }
        #expect(bodies.withValue { $0 } == 0)
        // An exclusive caller is admitted only once every holder has left, so
        // a share the cancelled caller kept would leave it queued forever.
        let exclusive = Job { try await turnstile.run { 2 } }
        queued.wait()
        release.signal()
        #expect(try holder.join().get() == 0)
        #expect(try exclusive.join().get() == 2)
        #expect(bodies.withValue { $0 } == 0)
    }

    @Test("queued matching snapshots are granted together after an exclusive holder")
    @available(macOS 15.0, iOS 18.0, tvOS 18.0, watchOS 11.0, *)
    func matchingSnapshotBatch() throws {
        let queued = Latch()
        let entered = Latch()
        let release = Latch()
        let readersEntered = Latch()
        let releaseReaders = Latch()
        let key = Libgit2Sandboxing.shared.snapshot(for: nil)
        let turnstile = Libgit2Turnstile(latches: .init(queued: { queued.signal() }))
        let holder = Job { try await turnstile.run { entered.signal(); release.wait(); return 0 } }
        defer { release.signal(); releaseReaders.signal(); releaseReaders.signal() }
        entered.wait()
        let first = Job {
            try await turnstile.run(sharing: key) { readersEntered.signal(); releaseReaders.wait(); return 1 }
        }
        queued.wait()
        let second = Job {
            try await turnstile.run(sharing: key) { readersEntered.signal(); releaseReaders.wait(); return 2 }
        }
        queued.wait()
        release.signal()
        readersEntered.wait()
        readersEntered.wait()
        releaseReaders.signal()
        releaseReaders.signal()
        #expect(try holder.join().get() == 0)
        #expect(try first.join().get() == 1)
        #expect(try second.join().get() == 2)
    }

    @Test("matching native leases retain options until their final holder exits")
    @available(macOS 15.0, iOS 18.0, tvOS 18.0, watchOS 11.0, *)
    func matchingNativeLeases() throws {
        Libgit2.ensureInitialized()
        // Keep unrelated parallel fixtures out of this controlled contention
        // scenario: a fair global queue may legitimately put them first.
        try Libgit2Sandboxing.shared.withOptionsLock { try checkMatchingNativeLeases() }
    }

    @available(macOS 15.0, iOS 18.0, tvOS 18.0, watchOS 11.0, *)
    private func checkMatchingNativeLeases() throws {
        let isolation = Libgit2Sandboxing()
        let turnstile = Libgit2Turnstile()
        let directory = TestTemporaryDirectory.root.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let entered = Latch()
        let release = Latch()
        let foreignEntered = Latch()
        let releaseForeign = Latch()
        let shell = Shell(environment: Environment(variables: ["HOME": "/shared-native-home"],
                                                    workingDirectory: "/"))
        let holder = Job {
            try await shell.withCurrent {
                let snapshot = isolation.snapshot(for: nil)
                return try await turnstile.run(sharing: snapshot) {
                    let diagnostics = ConfigDiagnosticSink()
                    return try isolation.runIsolated(snapshot: snapshot, diagnostics: diagnostics) {
                        entered.signal()
                        release.wait()
                        #expect(isolation.globalHome == "/shared-native-home")
                        #expect(Libgit2Sandboxing.diagnosticSink === diagnostics)
                        return 0
                    }
                }
            }
        }
        defer { release.signal(); releaseForeign.signal() }
        entered.wait()
        // Another fixture may configure a different system search path while
        // this native operation is held. Its policy must stay in its own task.
        let foreign = Job {
            Libgit2Sandboxing.$hostSystemSearchPath.withValue("/another-fixture-system") {
                foreignEntered.signal()
                releaseForeign.wait()
                return 0
            }
        }
        foreignEntered.wait()
        let reader = Job {
            try await shell.withCurrent {
                let snapshot = isolation.snapshot(for: nil)
                return try await turnstile.run(sharing: snapshot) {
                    try isolation.runIsolated(snapshot: snapshot) {
                        #expect(isolation.globalHome == "/shared-native-home")
                        // Local reads and commits must finish while another
                        // native operation retains matching options.
                        let repo = try Repository.initialize(at: directory, initialBranch: "main")
                        try repo.configSet("user.name", "T")
                        try repo.configSet("user.email", "t@e.com")
                        let commit = try repo.commitDetailed(
                            message: "independent", author: Signature(name: "T", email: "t@e.com"),
                            allowEmpty: true, env: [:], sign: .noSign)
                        #expect(try repo.currentBranch() == "main")
                        #expect(try repo.resolveOID("HEAD") == commit.sha)
                        return 1
                    }
                }
            }
        }
        #expect(try reader.join().get() == 1)
        // Ending a short read cannot restore options still leased by the push.
        #expect(isolation.globalHome == "/shared-native-home")
        release.signal()
        #expect(try holder.join().get() == 0)
        releaseForeign.signal()
        #expect(try foreign.join().get() == 0)
        isolation.withOptionsLock {
            #expect(isolation.globalHome == NSHomeDirectory())
            #expect(isolation.environment == .none)
        }
    }

    @Test("incompatible snapshots wait until every compatible holder exits")
    @available(macOS 15.0, iOS 18.0, tvOS 18.0, watchOS 11.0, *)
    func incompatibleSnapshotWaitsForFinalHolder() throws {
        let queued = Latch()
        let entered = Latch()
        let releaseFirst = Latch()
        let releaseSecond = Latch()
        let enteredExclusive = Box(false)
        let key = Libgit2Sandboxing.shared.snapshot(for: nil)
        let turnstile = Libgit2Turnstile(latches: .init(queued: { queued.signal() }))
        let first = Job {
            try await turnstile.run(sharing: key) { entered.signal(); releaseFirst.wait(); return 0 }
        }
        defer { releaseFirst.signal(); releaseSecond.signal() }
        entered.wait()
        let second = Job {
            try await turnstile.run(sharing: key) { entered.signal(); releaseSecond.wait(); return 1 }
        }
        entered.wait()
        let exclusive = Job {
            try await turnstile.run { enteredExclusive.withValue { $0 = true }; return 2 }
        }
        queued.wait()
        releaseFirst.signal()
        #expect(try first.join().get() == 0)
        #expect(!enteredExclusive.withValue { $0 })
        releaseSecond.signal()
        #expect(try second.join().get() == 1)
        #expect(try exclusive.join().get() == 2)
    }

    @Test("snapshot matching distinguishes missing home and explicit XDG configuration")
    func homeSnapshotDistinctions() async throws {
        let absent = await Shell(environment: Environment(variables: [:])).withCurrent {
            Libgit2Sandboxing.shared.snapshot(for: nil)
        }
        let empty = await Shell(environment: Environment(variables: ["HOME": ""])).withCurrent {
            Libgit2Sandboxing.shared.snapshot(for: nil)
        }
        let xdg = await Shell(environment: Environment(variables: ["XDG_CONFIG_HOME": "/.config"])).withCurrent {
            Libgit2Sandboxing.shared.snapshot(for: nil)
        }
        #expect(absent != empty)
        #expect(absent != xdg)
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
