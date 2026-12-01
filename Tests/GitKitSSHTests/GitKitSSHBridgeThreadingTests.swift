// Regression coverage for the PR #117 review finding (HIGH): `BlockingBridge.runBlocking`
// used to spawn a plain, unisolated `Task`, which Swift schedules onto its cooperative thread
// pool. `SwiftGit`'s `GitClient` drives libgit2 from `async` code (`Libgit2Sandboxing.runIsolated`,
// deliberately synchronous and `NSLock`-based), so the thread calling into `runBlocking` can
// itself already be a cooperative-pool thread — blocking it on a semaphore while the spawned
// `Task` waits for a pool thread of its own to free up deadlocks outright once the pool is
// exhausted (a single-core CI/agent sandbox, or several concurrent GitKitSSH operations in one
// process, per issue #113's stated MissionControl adoption).
//
// The fix gives every `runBlocking` task an SE-0417 task-executor preference backed by one
// dedicated, non-pool thread (`BlockingBridgeThreadExecutor`, in ForgeKit), so nonisolated async calls and
// their later resumptions do not depend on the cooperative pool having a free thread.
// See `GitKitSSHEndToEndTests.cloneCompletesUnderSaturatedCooperativePool` for the same guarantee
// exercised through a real clone over a throwaway `sshd`.
import Foundation
import Testing
import ForgeKit

// `.serialized`: `runBlockingCompletesUnderSaturatedPool` deliberately occupies every thread in
// the real cooperative pool. Swift Testing runs a suite's tests concurrently by default, so
// without this, that saturation would race against this suite's other tests' own pool usage
// (and vice versa) rather than against production code — a false failure in the test harness,
// not a regression in `BlockingBridge`.
@Suite("GitKitSSHBridge threading", .serialized)
struct GitKitSSHBridgeThreadingTests {

    @Test("runBlocking uses its own dedicated thread on SE-0417 runtimes")
    func runBlockingUsesDedicatedThread() async throws {
        guard #available(macOS 15.0, iOS 18.0, tvOS 18.0, watchOS 11.0, *) else { return }
        // Sequential calls reuse one idle bridge thread only while no other suite's push holds
        // or returns bridge threads in between.
        try await SSHTransportRegistration.exclusively { try Self.assertDedicatedThreadReuse() }
    }

    @available(macOS 15.0, iOS 18.0, tvOS 18.0, watchOS 11.0, *)
    private static func assertDedicatedThreadReuse() throws {
        // Linux threads inherit the process name. Compare actual Thread identities so a
        // naming failure cannot be mistaken for an executor hop (issue #139), and check
        // that the task-executor preference also survives a real async suspension.
        let caller = currentThreadIdentity()
        for _ in 0..<200 {
            let (first, name, resumed) = try BlockingBridge.runBlocking {
                let first = currentThreadIdentity()
                let name = currentThreadName()
                try await Task.sleep(nanoseconds: 1_000_000)
                return (first, name, currentThreadIdentity())
            }
            let second = try BlockingBridge.runBlocking { currentThreadIdentity() }
            #expect(first != caller)
            #expect(first == resumed)
            #expect(first == second)
            #expect(name == "BlockingBridge")
        }
    }

    @Test("runBlocking completes even with every cooperative-pool thread already blocked")
    func runBlockingCompletesUnderSaturatedPool() throws {
        guard #available(macOS 15.0, iOS 18.0, tvOS 18.0, watchOS 11.0, *) else { return }

        poolSaturationLock.lock()
        defer { poolSaturationLock.unlock() }

        let release = saturateCooperativePool(count: ProcessInfo.processInfo.activeProcessorCount)
        defer { release() }

        // Verified from a plain OS thread, not a `Task` — this test has just exhausted the real
        // cooperative pool, so even the timeout race in `withTestTimeout` would have nowhere to
        // schedule its own racer task.
        let result = try runOnDetachedThread(timeoutSeconds: 5) {
            try BlockingBridge.runBlocking { 42 }
        }
        #expect(result == 42)
    }

    @Test("two concurrent runBlocking calls both complete without deadlocking each other")
    func concurrentRunBlockingCallsBothComplete() async throws {
        let (first, second) = try await withTestTimeout(seconds: 5) {
            async let first = Task.detached {
                try BlockingBridge.runBlocking { () async throws -> Int in
                    try await Task.sleep(nanoseconds: 100_000_000)
                    return 1
                }
            }.value
            async let second = Task.detached {
                try BlockingBridge.runBlocking { () async throws -> Int in
                    try await Task.sleep(nanoseconds: 100_000_000)
                    return 2
                }
            }.value
            return try await (first, second)
        }
        #expect(first == 1)
        #expect(second == 2)
    }
}
