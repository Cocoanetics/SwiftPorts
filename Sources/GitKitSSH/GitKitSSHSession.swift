/// One remote git command's SSH exec session, as ``GitKitSSHChannel`` drives it. Production wraps
/// an `SSHClient` and its exec channel (``GitKitSSHExecSession``); the internal seam lets tests
/// drive the production channel over a session they control.
protocol GitKitSSHSession: AnyObject, Sendable {
    var stdout: AsyncStream<[UInt8]> { get }
    var stderr: AsyncStream<[UInt8]> { get }
    func write(_ bytes: [UInt8]) async throws
    var exitStatus: Int32 { get async throws }

    /// Requests the connection's closure without waiting, settling every pending `write`,
    /// `exitStatus` and `stdout` wait. Runs from task-cancellation handlers, on any thread.
    func abort()

    /// Blocking, idempotent teardown of the whole connection. Never called on an event loop.
    func close()
}
