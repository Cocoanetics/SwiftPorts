import Foundation
@testable import GitKitSSH

/// A `GitKitSSHSession` whose peer stalls: stdout yields at most a `git-receive-pack` ref
/// advertisement and then never another byte, writes never complete and the exit status never
/// arrives — until `abort()` or `close()` tears the session down, exactly the way only closing
/// the connection settles SSHKit's pending NIO futures.
final class ControlledSSHSession: GitKitSSHSession, @unchecked Sendable {
    let stdout: AsyncStream<[UInt8]>
    let stderr: AsyncStream<[UInt8]>
    /// Signalled once a read or write is waiting on the stalled peer.
    let blocked = DispatchSemaphore(value: 0)
    private let stderrContinuation: AsyncStream<[UInt8]>.Continuation
    private let teardown = ReleaseGate()
    private let lock = NSLock()
    private var abortCount = 0
    private var closeCount = 0

    struct TornDown: Error {}

    /// - parameter advertise: yield a ref advertisement for an empty repository first, so the
    ///   push gets as far as writing its commands and pack.
    init(advertise: Bool) {
        let (stderr, stderrContinuation) = AsyncStream<[UInt8]>.makeStream()
        self.stderr = stderr
        self.stderrContinuation = stderrContinuation
        let advertisement = Advertisement(pending: advertise)
        let teardown = self.teardown
        let blocked = self.blocked
        self.stdout = AsyncStream(unfolding: {
            if let bytes = advertisement.take() { return bytes }
            blocked.signal()
            await teardown.wait()
            return nil
        })
    }

    var aborted: Bool { lock.withLock { abortCount > 0 } }
    var closed: Bool { lock.withLock { closeCount > 0 } }

    func write(_ bytes: [UInt8]) async throws {
        blocked.signal()
        await teardown.wait()
        throw TornDown()
    }

    var exitStatus: Int32 {
        get async throws {
            await teardown.wait()
            throw TornDown()
        }
    }

    func abort() {
        lock.withLock { abortCount += 1 }
        tearDown()
    }

    func close() {
        lock.withLock { closeCount += 1 }
        tearDown()
    }

    /// The watchdog's way out when a regression never tears the session down.
    func tearDown() {
        teardown.open()
        stderrContinuation.finish()
    }

    /// `git-receive-pack`'s v0 advertisement for a repository with no refs.
    private final class Advertisement: @unchecked Sendable {
        private let lock = NSLock()
        private var pending: Bool

        init(pending: Bool) {
            self.pending = pending
        }

        func take() -> [UInt8]? {
            guard lock.withLock({ defer { pending = false }; return pending }) else { return nil }
            let line = String(repeating: "0", count: 40) + " capabilities^{}\0report-status delete-refs ofs-delta\n"
            return Array((String(format: "%04x", line.utf8.count + 4) + line + "0000").utf8)
        }
    }
}
