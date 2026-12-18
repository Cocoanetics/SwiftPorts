import Foundation
import NIOCore
import NIOSSH

/// User-authentication replies `InProcessSSHServer`'s `.stall` policy never sends, held until the
/// server shuts down so the promises settle instead of leaking (NIO traps on a leaked promise in
/// debug builds).
final class ParkedAuthenticationResponses: @unchecked Sendable {
    private let lock = NSLock()
    private var promises: [EventLoopPromise<NIOSSHUserAuthenticationOutcome>] = []
    private var anyParked = false
    private var shutDown = false
    private var waiters: [CheckedContinuation<Bool, Never>] = []

    func park(_ promise: EventLoopPromise<NIOSSHUserAuthenticationOutcome>) {
        let waiters: [CheckedContinuation<Bool, Never>]? = self.lock.withLock {
            guard !self.shutDown else { return nil }
            self.anyParked = true
            self.promises.append(promise)
            defer { self.waiters = [] }
            return self.waiters
        }
        guard let waiters else {
            promise.fail(ChannelError.ioOnClosedChannel)
            return
        }
        for waiter in waiters {
            waiter.resume(returning: true)
        }
    }

    /// Whether a reply got parked: waits until the first one is (`true`) or the server shuts down
    /// without one (`false`), answering at once if either already happened. Reaching the server
    /// takes the rest of the handshake — several round trips on two event loops — which a starved
    /// runner can stretch past any short deadline (issue #346), so this has none of its own; a
    /// test bounds it with a `FixtureWatchdog` that shuts the server down.
    func parked() async -> Bool {
        await withCheckedContinuation { continuation in
            let settled: Bool? = self.lock.withLock {
                if self.anyParked { return true }
                if self.shutDown { return false }
                self.waiters.append(continuation)
                return nil
            }
            if let settled {
                continuation.resume(returning: settled)
            }
        }
    }

    func failAll() {
        let (promises, waiters) = self.lock.withLock {
            self.shutDown = true
            defer {
                self.promises = []
                self.waiters = []
            }
            return (self.promises, self.waiters)
        }
        for promise in promises {
            promise.fail(ChannelError.ioOnClosedChannel)
        }
        for waiter in waiters {
            waiter.resume(returning: false)
        }
    }
}
