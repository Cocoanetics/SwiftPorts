import Foundation
@testable import GitKitSSH

/// Where a ``ControlledSSHConnector``-backed push stalls.
enum PushStall: CaseIterable, Sendable {
    /// Connected; the first read of the ref advertisement never returns.
    case read
    /// The advertisement arrives; writing the commands and pack never completes.
    case write
    /// Connecting never completes, but ends on cancellation the way SSHKit's connect does.
    case connect
    /// Connecting ignores cancellation and succeeds after it — the bridge must close the
    /// session nobody receives.
    case connectSucceedsAfterCancel
}

/// The provider's connector seam, handing out ``ControlledSSHSession``s.
final class ControlledSSHConnector: @unchecked Sendable {
    let stall: PushStall
    /// Signalled once the push is blocked at `stall`.
    let blocked = DispatchSemaphore(value: 0)
    private let connectGate = ReleaseGate()
    private let lock = NSLock()
    private var sessions: [ControlledSSHSession] = []

    init(stall: PushStall) {
        self.stall = stall
    }

    var openedSessions: [ControlledSSHSession] { lock.withLock { sessions } }

    func connect(host: String, port: Int?, user: String?, remoteCommand: String) async throws -> any GitKitSSHSession {
        switch stall {
        case .read, .write:
            break
        case .connect:
            blocked.signal()
            await withTaskCancellationHandler {
                await connectGate.wait()
            } onCancel: {
                connectGate.open()
            }
            try Task.checkCancellation()
        case .connectSucceedsAfterCancel:
            blocked.signal()
            await connectGate.wait()
        }
        let session = ControlledSSHSession(advertise: stall == .write)
        lock.withLock { sessions.append(session) }
        if stall == .read || stall == .write {
            Thread.detachNewThread { [blocked] in
                session.blocked.wait()
                blocked.signal()
            }
        }
        return session
    }

    /// Lets a stalled connect finish.
    func completeConnect() {
        connectGate.open()
    }

    /// The watchdog's way out: releases every stall.
    func releaseAll() {
        connectGate.open()
        for session in openedSessions { session.tearDown() }
    }
}
