import Foundation
import GitKit

/// GitKit has one process-wide SSH transport slot. Every suite that registers a provider goes
/// through here, so tests in different suites (which Swift Testing runs concurrently) take turns
/// at it instead of failing with "already registered" or swapping a provider out from under each
/// other. The same turn also keeps the bridge-thread-identity test from sharing
/// `BlockingBridge`'s thread pool with suites whose pushes hold bridge threads.
final class SSHTransportRegistration: Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var held = false
    nonisolated(unsafe) private static var waiters: [CheckedContinuation<Void, Never>] = []

    private init() {}

    static func register(_ provider: any GitSSHTransportProvider) async throws -> SSHTransportRegistration {
        await acquire()
        do {
            try GitSSHTransport.register(provider)
        } catch {
            Self.release()
            throw error
        }
        return SSHTransportRegistration()
    }

    /// Runs `body` holding the turn, without registering a provider.
    static func exclusively<T>(_ body: () throws -> T) async rethrows -> T {
        await acquire()
        defer { release() }
        return try body()
    }

    private static func acquire() async {
        await withCheckedContinuation { (turn: CheckedContinuation<Void, Never>) in
            let granted = lock.withLock {
                if held {
                    waiters.append(turn)
                    return false
                }
                held = true
                return true
            }
            if granted { turn.resume() }
        }
    }

    /// Unregisters the provider and hands the slot to the next waiting test.
    func unregister() {
        GitSSHTransport.unregister()
        Self.release()
    }

    private static func release() {
        let next = lock.withLock {
            if waiters.isEmpty {
                held = false
                return nil as CheckedContinuation<Void, Never>?
            }
            return waiters.removeFirst()
        }
        next?.resume()
    }
}
