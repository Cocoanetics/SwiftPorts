import Foundation
import NIOCore

/// The socket of one `SSHClient.connect` attempt, for cancellation. `ClientBootstrap.connect`
/// returns no channel until TCP connect finishes, and its future ignores task cancellation; the
/// channel initializer runs before connecting, so `adopt` hands the socket over early enough for
/// `cancel` to close it — failing an in-flight connect at once and closing a connection that
/// succeeds after cancellation won.
final class SSHConnectionAttempt: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private var channel: Channel?

    /// Records `channel` as this attempt's socket. Returns `false`, having closed it, when
    /// cancellation already won.
    func adopt(_ channel: Channel) -> Bool {
        let cancelled = lock.withLock {
            if !self.cancelled { self.channel = channel }
            return self.cancelled
        }
        if cancelled { channel.close(promise: nil) }
        return !cancelled
    }

    /// Closes the socket, if adopted, and refuses any later one. Never blocks.
    func cancel() {
        let channel = lock.withLock {
            cancelled = true
            return self.channel
        }
        channel?.close(promise: nil)
    }
}
