import NIOCore

extension EventLoopFuture where Value: Sendable {
    /// `get()` for a wait that task cancellation must end. `EventLoopFuture.get()` ignores
    /// cancellation, so `teardown` runs instead — without blocking, since it may run on any
    /// thread — and must make this future settle (closing the connection fails every promise
    /// pending on it). The wait still ends with the future's own settlement; nothing is abandoned.
    ///
    /// A future that succeeds as cancellation arrives still throws `CancellationError`:
    /// `teardown` has already run, so its value — a channel, a completed write — would belong to
    /// a connection that is being torn down.
    func get(tearingDownOnCancel teardown: @escaping @Sendable () -> Void) async throws -> Value {
        let value = try await withTaskCancellationHandler {
            try await self.get()
        } onCancel: {
            teardown()
        }
        try Task.checkCancellation()
        return value
    }
}
