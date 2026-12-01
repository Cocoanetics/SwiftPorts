import Foundation

/// A wait that ends only when the gate opens — deliberately not on task cancellation, like a
/// SwiftNIO future's `get()`. Stands in for an SSH peer that never answers until the connection
/// is torn down.
final class ReleaseGate: @unchecked Sendable {
    private let lock = NSLock()
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        await withCheckedContinuation { (waiter: CheckedContinuation<Void, Never>) in
            let open = lock.withLock {
                if !isOpen { waiters.append(waiter) }
                return isOpen
            }
            if open { waiter.resume() }
        }
    }

    func open() {
        let waiters = lock.withLock {
            isOpen = true
            defer { self.waiters = [] }
            return self.waiters
        }
        for waiter in waiters { waiter.resume() }
    }
}
