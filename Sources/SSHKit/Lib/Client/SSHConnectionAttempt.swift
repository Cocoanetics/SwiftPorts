import Foundation
import NIOCore

/// The sockets of one `SSHClient.connect` attempt, for cancellation. `ClientBootstrap.connect`
/// returns no channel until TCP connect finishes, and its future ignores task cancellation; the
/// channel initializer runs before connecting, so `adopt` hands each socket over early enough for
/// `cancel` to close it — failing an in-flight connect at once and closing a connection that
/// succeeds after cancellation won.
///
/// A host name can resolve to several addresses, and NIO's Happy Eyeballs connector then runs the
/// initializer once per candidate, keeping several sockets connecting at once. Every one is kept
/// here: closing only the latest would leave an earlier candidate connecting until the bootstrap's
/// own connect timeout.
final class SSHConnectionAttempt: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private var channels: [Channel] = []

    /// Records `channel` as one of this attempt's sockets. Returns `false`, having closed it, when
    /// cancellation already won.
    func adopt(_ channel: Channel) -> Bool {
        let cancelled = lock.withLock {
            if !self.cancelled { self.channels.append(channel) }
            return self.cancelled
        }
        if cancelled { channel.close(promise: nil) }
        return !cancelled
    }

    /// Closes every adopted socket and refuses any later one. Never blocks.
    func cancel() {
        let channels = lock.withLock {
            cancelled = true
            return self.channels
        }
        for channel in channels {
            channel.close(promise: nil)
        }
    }
}
