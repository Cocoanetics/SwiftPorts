import Foundation

/// Forces a stalled fixture loose if a test has not finished within `seconds`, so a regression
/// fails instead of hanging the suite. Runs on its own OS thread, independent of the cooperative
/// pool and of the code under test. Tests assert it was never needed, so `seconds` must leave a
/// heavily loaded runner room to finish a cancellation that works (#354).
final class FixtureWatchdog: @unchecked Sendable {
    private let finished = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var didFire = false

    init(seconds: Double, rescue: @escaping @Sendable () -> Void) {
        Thread.detachNewThread { [finished, self] in
            guard finished.wait(timeout: .now() + seconds) == .timedOut else { return }
            self.lock.withLock { self.didFire = true }
            rescue()
        }
    }

    /// Stops the watchdog; returns whether it had to rescue the fixture.
    func disarm() -> Bool {
        finished.signal()
        return lock.withLock { didFire }
    }
}
