#if !os(Windows)
import Foundation
import NIOCore

/// The connections an `SSHAgentServer` has accepted, so `stop()` can close them; one accepted
/// after `closeAll()` is closed straight away.
final class SSHAgentConnections: @unchecked Sendable {
    private let lock = NSLock()
    private var channels: [ObjectIdentifier: Channel] = [:]
    private var closed = false

    func insert(_ channel: Channel) {
        let id = ObjectIdentifier(channel)
        let accepted = lock.withLock { () -> Bool in
            guard !closed else { return false }
            channels[id] = channel
            return true
        }
        guard accepted else {
            channel.close(promise: nil)
            return
        }
        channel.closeFuture.whenComplete { [weak self] _ in
            guard let self else { return }
            lock.withLock { _ = channels.removeValue(forKey: id) }
        }
    }

    func closeAll() -> [Channel] {
        lock.withLock {
            closed = true
            defer { channels = [:] }
            return Array(channels.values)
        }
    }
}
#endif
