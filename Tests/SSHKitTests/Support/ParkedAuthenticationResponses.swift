import Foundation
import NIOCore
import NIOSSH

/// User-authentication replies `InProcessSSHServer`'s `.stall` policy never sends, held until the
/// server shuts down so the promises settle instead of leaking (NIO traps on a leaked promise in
/// debug builds).
final class ParkedAuthenticationResponses: @unchecked Sendable {
    let parked = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var promises: [EventLoopPromise<NIOSSHUserAuthenticationOutcome>] = []

    func park(_ promise: EventLoopPromise<NIOSSHUserAuthenticationOutcome>) {
        self.lock.withLock { self.promises.append(promise) }
        self.parked.signal()
    }

    func failAll() {
        let promises = self.lock.withLock {
            defer { self.promises = [] }
            return self.promises
        }
        for promise in promises {
            promise.fail(ChannelError.ioOnClosedChannel)
        }
    }
}
