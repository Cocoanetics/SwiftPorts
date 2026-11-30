import NIOCore

extension EventLoopFuture where Value: Sendable {
    /// `get()` for a wait that task cancellation must end. `EventLoopFuture.get()` ignores
    /// cancellation, so `teardown` runs instead — without blocking, since it may run on any
    /// thread — and must make this future settle (closing the connection fails every promise
    /// pending on it). The wait still ends with the future's own outcome; nothing is abandoned.
    func get(tearingDownOnCancel teardown: @escaping @Sendable () -> Void) async throws -> Value {
        try await withTaskCancellationHandler {
            try await self.get()
        } onCancel: {
            teardown()
        }
    }
}
