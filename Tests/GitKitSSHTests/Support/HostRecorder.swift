import Foundation

/// The hosts an `SSHIdentityProvider` was asked about, recorded from any thread.
final class HostRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [String] = []

    func record(_ host: String) { lock.withLock { recorded.append(host) } }

    var hosts: [String] { lock.withLock { recorded } }
}
