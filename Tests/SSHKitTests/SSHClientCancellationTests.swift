// Gated off Windows like `SSHClientTests`: a client-side `NIOSSHHandler` traps in swift-nio-ssh's
// CSPRNG there (see Docs/SSH.md).
#if !os(Windows)
import Foundation
import NIOCore
import NIOEmbedded
import NIOPosix
import NIOSSH
import Testing

@_spi(GitKitSSH) @testable import SSHKit

/// Issue #300: `EventLoopFuture.get()` ignores task cancellation, so every wait `SSHClient` and
/// `SSHExecChannel` make on a NIO future has to tear the connection down when cancelled — and the
/// teardown, not abandonment, is what has to end the wait. Each test cancels a wait that a stalled
/// peer would otherwise hold forever, then proves the socket closed and the event-loop group
/// shut down. A watchdog shuts the peer down if a regression never settles the wait, so the
/// suite fails instead of hanging; each test asserts it was not needed.
@Suite("SSHClient cancellation")
struct SSHClientCancellationTests {
    @Test("cancelled before socket acquisition: no connection attempt, no event-loop group")
    func cancelledBeforeSocketAcquisition() async throws {
        let listener = try await SilentTCPListener.start()
        defer { Task { try? await listener.shutdown() } }
        let shutdowns = DispatchSemaphore(value: 0)
        let observer: @Sendable () -> Void = { shutdowns.signal() }
        let port = listener.port

        let task = Task {
            try await SSHClient.$eventLoopGroupShutdownObserver.withValue(observer) {
                withUnsafeCurrentTask { $0?.cancel() }
                return try await Self.connect(port: port, knownHosts: KnownHostsStore())
            }
        }

        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(await signalled(listener.accepted, timeout: 0.3) == false)
        #expect(await signalled(shutdowns, timeout: 0.3) == false)
    }

    @Test("a stalled handshake ends on cancellation, closing the socket and the event-loop group")
    func stalledHandshake() async throws {
        let listener = try await SilentTCPListener.start()
        defer { Task { try? await listener.shutdown() } }
        let shutdowns = DispatchSemaphore(value: 0)
        let observer: @Sendable () -> Void = { shutdowns.signal() }
        let port = listener.port

        let watchdog = FixtureWatchdog(seconds: 10) { Task { try? await listener.shutdown() } }
        let task = Task {
            try await SSHClient.$eventLoopGroupShutdownObserver.withValue(observer) {
                try await Self.connect(port: port, knownHosts: KnownHostsStore())
            }
        }
        #expect(await signalled(listener.accepted))

        let start = ContinuousClock.now
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(ContinuousClock.now - start < .seconds(5))
        #expect(await signalled(listener.closed))
        #expect(await signalled(shutdowns))
        #expect(watchdog.disarm() == false)
    }

    @Test("a stalled session establishment ends on cancellation and closes the connection")
    func stalledSessionEstablishment() async throws {
        let server = try await InProcessSSHServer.start(authentication: .stall)
        defer { Task { try? await server.shutdown() } }
        let shutdowns = DispatchSemaphore(value: 0)
        let observer: @Sendable () -> Void = { shutdowns.signal() }
        let client = try await SSHClient.$eventLoopGroupShutdownObserver.withValue(observer) {
            try await Self.connect(to: server)
        }

        let watchdog = FixtureWatchdog(seconds: 10) { Task { try? await server.shutdown() } }
        let task = Task { try await client.exec("git-upload-pack '/repo.git'") }
        #expect(await server.parkedAuthentication.parked())

        let start = ContinuousClock.now
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(ContinuousClock.now - start < .seconds(5))
        #expect(await signalled(server.connectionClosed))
        #expect(watchdog.disarm() == false)

        try await client.close()
        #expect(await signalled(shutdowns))
    }

    /// MissionControl#1078: a session open held in authorization while the public `close()` runs
    /// to completion. The failed open must not touch the event loop after `close()` has shut it
    /// down — completing its exit-status promise there was dropped, then trapped as a leaking
    /// promise. The observer holds the failing open until the group is gone, so the old ordering
    /// fails every time rather than by timing.
    @Test("a session open pending in authorization fails cleanly when close() shuts the loop down")
    func concurrentCloseDuringHeldAuthorization() async throws {
        let server = try await InProcessSSHServer.start(authentication: .stall)
        defer { Task { try? await server.shutdown() } }
        let shutdowns = DispatchSemaphore(value: 0)
        let observer: @Sendable () -> Void = { shutdowns.signal() }
        let client = try await SSHClient.$eventLoopGroupShutdownObserver.withValue(observer) {
            try await Self.connect(to: server)
        }
        let closed = DispatchSemaphore(value: 0)
        let holdUntilClosed: @Sendable () async -> Void = { _ = await signalled(closed) }

        let watchdog = FixtureWatchdog(seconds: 10) { Task { try? await server.shutdown() } }
        let task = Task {
            try await SSHClient.$sessionOpenFailureObserver.withValue(holdUntilClosed) {
                try await client.exec("git-upload-pack '/repo.git'")
            }
        }
        #expect(await server.parkedAuthentication.parked())
        #expect(watchdog.disarm() == false)

        try await client.close()
        #expect(await signalled(shutdowns))
        closed.signal()

        await #expect(throws: (any Error).self) { try await task.value }
        #expect(await signalled(server.connectionClosed))
    }

    @Test("opening a session after close() throws instead of scheduling on the stopped loop")
    func sessionAfterClose() async throws {
        let server = try await InProcessSSHServer.start(authentication: .acceptAnyPublicKey)
        defer { Task { try? await server.shutdown() } }
        let client = try await Self.connect(to: server)
        try await client.close()

        await #expect(throws: ChannelError.ioOnClosedChannel) { try await client.exec("true") }
        await #expect(throws: ChannelError.ioOnClosedChannel) { try await client.shell() }
        client.abort()
    }

    @Test("an exec channel kept after its client closed throws instead of using the stopped loop")
    func retainedExecAfterClose() async throws {
        let server = try await InProcessSSHServer.start(authentication: .acceptAnyPublicKey, execBehavior: .stall)
        defer { Task { try? await server.shutdown() } }
        let client = try await Self.connect(to: server)
        let exec = try await client.exec("git-receive-pack '/repo.git'")
        try await client.close()
        let watchdog = FixtureWatchdog(seconds: 10) { Task { try? await server.shutdown() } }

        await #expect(throws: ChannelError.ioOnClosedChannel) { try await exec.write([0x61]) }
        await #expect(throws: ChannelError.ioOnClosedChannel) { try await exec.closeStdin() }
        await #expect(throws: ChannelError.ioOnClosedChannel) {
            try await exec.sendWindowChange(columns: 80, rows: 24)
        }
        await #expect(throws: ChannelError.ioOnClosedChannel) { _ = try await exec.exitStatus }
        await #expect(throws: ChannelError.ioOnClosedChannel) { try await exec.waitUntilClosed() }
        #expect(watchdog.disarm() == false)
    }

    /// An admitted wait held between admission and registering its `get()` callback while
    /// `close()` runs: the loop must stay up until the wait has registered and resumed, or the
    /// callback is dropped and the caller hangs.
    @Test("close() keeps the event loop up until an admitted wait has registered and resumed")
    func closeDuringAdmittedWaitRegistration() async throws {
        let server = try await InProcessSSHServer.start(authentication: .acceptAnyPublicKey, execBehavior: .stall)
        defer { Task { try? await server.shutdown() } }
        let shutdowns = DispatchSemaphore(value: 0)
        let observer: @Sendable () -> Void = { shutdowns.signal() }
        let client = try await SSHClient.$eventLoopGroupShutdownObserver.withValue(observer) {
            try await Self.connect(to: server)
        }
        let exec = try await client.exec("git-receive-pack '/repo.git'")

        let held = DispatchSemaphore(value: 0)
        let shutDownWhileHeld = DispatchSemaphore(value: 0)
        let hold: @Sendable () async -> Void = {
            held.signal()
            if await signalled(shutdowns, timeout: 0.5) {
                shutDownWhileHeld.signal()
                shutdowns.signal()
            }
        }
        let finished = DispatchSemaphore(value: 0)
        let wait = Task {
            defer { finished.signal() }
            _ = try await SSHConnectionLifecycle.$admittedLatch.withValue(hold) { try await exec.exitStatus }
        }
        #expect(await signalled(held))
        let closing = Task { try await client.close() }

        // A regression leaves the wait hung on a stopped loop; fail instead of hanging.
        let resumed = await signalled(finished)
        #expect(resumed)
        #expect(await signalled(shutDownWhileHeld, timeout: 0) == false)
        if resumed {
            await #expect(throws: (any Error).self) { try await wait.value }
            try await closing.value
            #expect(await signalled(shutdowns))
        }
    }

    /// Session opens, a pending exit status and a pending write, plus new opens started at the
    /// same moment as `close()`: every one must end — none may register its wait on a loop that
    /// `close()` already shut down — and the group must shut down exactly once.
    @Test("waits pending or starting while close() runs all end, and the loop shuts down once")
    func concurrentWaitsDuringClose() async throws {
        let server = try await InProcessSSHServer.start(authentication: .acceptAnyPublicKey, execBehavior: .stall)
        defer { Task { try? await server.shutdown() } }
        for _ in 0..<10 {
            let shutdowns = DispatchSemaphore(value: 0)
            let observer: @Sendable () -> Void = { shutdowns.signal() }
            let client = try await SSHClient.$eventLoopGroupShutdownObserver.withValue(observer) {
                try await Self.connect(to: server)
            }
            let exec = try await client.exec("git-receive-pack '/repo.git'")
            let watchdog = FixtureWatchdog(seconds: 10) { Task { try? await server.shutdown() } }

            let pending = [
                Task { _ = try await exec.exitStatus },
                Task { try await exec.write([UInt8](repeating: 0x61, count: 16 << 20)) }
            ]
            let racing = (0..<8).map { _ in Task { _ = try await client.exec("true") } }
            try await Task.sleep(nanoseconds: 20_000_000)
            try await client.close()

            for task in pending + racing {
                _ = await task.result
            }
            #expect(await signalled(shutdowns))
            #expect(await signalled(shutdowns, timeout: 0.1) == false)
            #expect(watchdog.disarm() == false)
        }
    }

    @Test("a pending exit status settles on cancellation and the output streams finish")
    func pendingExitStatus() async throws {
        let server = try await InProcessSSHServer.start(authentication: .acceptAnyPublicKey, execBehavior: .stall)
        defer { Task { try? await server.shutdown() } }
        let client = try await Self.connect(to: server)
        let exec = try await client.exec("git-upload-pack '/repo.git'")

        let watchdog = FixtureWatchdog(seconds: 10) { Task { try? await server.shutdown() } }
        let task = Task { try await exec.exitStatus }
        try await Task.sleep(nanoseconds: 100_000_000)

        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(await signalled(server.connectionClosed))
        #expect(watchdog.disarm() == false)
        for await _ in exec.stdout {}
        for await _ in exec.stderr {}
        try await client.close()
    }

    @Test("a write the peer never drains settles on cancellation")
    func pendingWrite() async throws {
        let server = try await InProcessSSHServer.start(authentication: .acceptAnyPublicKey, execBehavior: .stall)
        defer { Task { try? await server.shutdown() } }
        let client = try await Self.connect(to: server)
        let exec = try await client.exec("git-receive-pack '/repo.git'")

        let watchdog = FixtureWatchdog(seconds: 10) { Task { try? await server.shutdown() } }
        // Twice the peer's 8 MiB channel window (swift-nio-ssh: 128 KiB packets × 64), which it
        // never replenishes.
        let task = Task { try await exec.write([UInt8](repeating: 0x61, count: 16 << 20)) }
        try await Task.sleep(nanoseconds: 200_000_000)

        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(await signalled(server.connectionClosed))
        #expect(watchdog.disarm() == false)
        try await client.close()
    }

    @Test("a wait whose future succeeds as cancellation tears it down still throws")
    func successAfterCancellation() async throws {
        // A real loop: the wait registers its callback from whichever thread runs the task, and
        // `EmbeddedEventLoop` may only be used from the thread that created it.
        let future = MultiThreadedEventLoopGroup.singleton.any().makeSucceededFuture(42)
        let tornDown = DispatchSemaphore(value: 0)

        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await future.get(tearingDownOnCancel: { tornDown.signal() })
        }

        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(await signalled(tornDown))
    }

    @Test("a socket adopted after cancellation won is closed, and cancellation closes an adopted one",
          arguments: [false, true])
    func lateSocket(cancelFirst: Bool) throws {
        let attempt = SSHConnectionAttempt()
        let channel = EmbeddedChannel()
        try channel.connect(to: SocketAddress(ipAddress: "127.0.0.1", port: 22)).wait()
        #expect(channel.isActive)

        if cancelFirst {
            attempt.cancel()
            #expect(attempt.adopt(channel) == false)
        } else {
            #expect(attempt.adopt(channel))
            #expect(channel.isActive)
            attempt.cancel()
        }
        #expect(channel.isActive == false)
    }

    /// Happy Eyeballs runs the channel initializer once per resolved address and keeps several
    /// candidates connecting at once; cancellation must close all of them, not only the latest.
    @Test("cancellation closes every Happy Eyeballs candidate socket the attempt adopted")
    func everyCandidateSocketClosed() throws {
        let attempt = SSHConnectionAttempt()
        let candidates = [EmbeddedChannel(), EmbeddedChannel(), EmbeddedChannel()]
        for (index, candidate) in candidates.enumerated() {
            try candidate.connect(to: SocketAddress(ipAddress: "127.0.0.1", port: 22 + index)).wait()
            #expect(attempt.adopt(candidate))
        }
        #expect(candidates.allSatisfy { $0.isActive })

        attempt.cancel()
        #expect(candidates.allSatisfy { !$0.isActive })
    }

    private static func connect(to server: InProcessSSHServer) async throws -> SSHClient {
        var knownHosts = KnownHostsStore()
        knownHosts.recordNewHost(
            SSHKnownHostsName.make(host: "127.0.0.1", port: server.port),
            publicKey: server.hostKey.publicKey,
            hashed: false
        )
        return try await self.connect(port: server.port, knownHosts: knownHosts)
    }

    private static func connect(port: Int, knownHosts: KnownHostsStore) async throws -> SSHClient {
        let identity = try await IdentityLoader.load(path: SSHKitFixtures.path("id_ed25519_test"))
        return try await SSHClient.connect(
            host: "127.0.0.1",
            port: port,
            username: "sshkit-tests",
            identities: [identity],
            knownHosts: knownHosts,
            strictHostKeyChecking: .yes
        )
    }
}

/// Waits for `semaphore` on a plain OS thread, so a stalled regression cannot also stall the
/// cooperative pool the test itself runs on.
private func signalled(_ semaphore: DispatchSemaphore, timeout: Double = 5) async -> Bool {
    await withCheckedContinuation { continuation in
        Thread.detachNewThread {
            continuation.resume(returning: semaphore.wait(timeout: .now() + timeout) == .success)
        }
    }
}
#endif
