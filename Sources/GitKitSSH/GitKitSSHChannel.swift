import ForgeKit
import GitKit

/// Bridges one SSHKit exec channel to GitKit's synchronous
/// ``GitSSHChannel`` contract. libgit2 calls `read`/`write`/`close`
/// serially, from a single thread, for the lifetime of one connection
/// (see `SSHSubtransportContext` in GitKit's `SSHTransportBridge.swift`)
/// — so the unsynchronized mutable state below (`pendingStdout`, the
/// stdout iterator) is safe despite not being statically `Sendable`.
///
/// Every wait runs in a bridge that inherits the native operation's
/// cancellation (`BlockingBridgeCancellationScope`). Cancelling it aborts
/// the SSH connection, so a stalled peer cannot hold libgit2's thread —
/// and with it the libgit2 turn — after the operation was cancelled.
final class GitKitSSHChannel: GitSSHChannel, @unchecked Sendable {
    private let session: any GitKitSSHSession
    private var stdoutIterator: AsyncStream<[UInt8]>.Iterator
    private var pendingStdout: [UInt8] = []
    private let stderrCollector: GitKitSSHStderrCollector

    init(session: any GitKitSSHSession) {
        self.session = session
        self.stdoutIterator = session.stdout.makeAsyncIterator()
        self.stderrCollector = GitKitSSHStderrCollector(stream: session.stderr)
    }

    func read(into buffer: UnsafeMutableRawBufferPointer) throws -> Int {
        guard let base = buffer.baseAddress, buffer.count > 0 else { return 0 }

        // `AsyncStream`'s producer side could in principle yield an empty
        // chunk; skip over it rather than treating it as EOF (`nil` is
        // the only true end-of-stream signal).
        while pendingStdout.isEmpty {
            guard let chunk = try bridge({ await self.stdoutIterator.next() }) else {
                try bridge { try await self.failIfRemoteCommandFailed() }
                return 0
            }
            pendingStdout = chunk
        }

        let n = min(pendingStdout.count, buffer.count)
        pendingStdout.withUnsafeBufferPointer { source in
            base.copyMemory(from: source.baseAddress!, byteCount: n)
        }
        pendingStdout.removeFirst(n)
        return n
    }

    func write(_ buffer: UnsafeRawBufferPointer) throws {
        guard let base = buffer.baseAddress, buffer.count > 0 else { return }
        let bytes = [UInt8](UnsafeRawBufferPointer(start: base, count: buffer.count))
        try bridge { try await self.session.write(bytes) }
    }

    /// Runs on libgit2's thread, outside any (possibly cancelled) bridge.
    func close() {
        session.close()
    }

    /// Bridges one wait on the session. SwiftNIO's futures ignore task
    /// cancellation, so cancelling the bridge aborts the connection, which
    /// settles the wait.
    private func bridge<T: Sendable>(_ operation: @escaping @Sendable () async throws -> T) throws -> T {
        try BlockingBridge.runBlocking { [session] in
            try await withTaskCancellationHandler {
                try await operation()
            } onCancel: {
                session.abort()
            }
        }
    }

    /// Called once `stdout` hits EOF. The exit status and any stderr the
    /// remote wrote are both only meaningful once the channel has gone
    /// fully inactive — which is also when `stdout`'s stream finishes
    /// (`SSHExecChannelHandler.channelInactive` fires the exit-status
    /// event before it finishes both streams) — so this is the first
    /// point either can be read reliably. A non-zero exit throws,
    /// surfacing the remote's actual diagnostic (e.g. "repository not
    /// found") through GitKit's error path instead of the generic
    /// EOF/protocol failure libgit2 would otherwise report.
    private func failIfRemoteCommandFailed() async throws {
        let status = (try? await session.exitStatus) ?? 0
        guard status != 0 else { return }
        let stderrText = await stderrCollector.waitAndDrain()
        throw GitKitSSHRemoteCommandError(exitStatus: status, stderrText: stderrText)
    }
}
