// Issue #300: cancelling a git operation whose SSH peer has stalled must end libgit2's blocking
// transport call, unwind the native operation, close the SSH connection and pass the libgit2
// turn on — so a queued, unrelated operation runs at once instead of waiting forever behind a
// push nobody wants any more.
import Foundation
import ForgeKit
import GitKit
import ShellKit
import Testing
import SwiftPortsTestSupport
@testable import GitKitSSH
@testable import SwiftGit

@Suite("GitKitSSH cancellation")
struct GitKitSSHCancellationTests {
    enum Boundary: CaseIterable, Sendable {
        /// `GitRepositoryOperation.run`, as GitLFSKit drives native operations.
        case repositoryOperation
        /// A plain `GitClient.push`.
        case gitClient
    }

    @Test("cancelling a stalled push unwinds it, closes the session and releases the libgit2 turn",
          arguments: PushStall.allCases, Boundary.allCases)
    func stalledPush(stall: PushStall, boundary: Boundary) async throws {
        // Take the turn before any git work: building the fixture runs native operations on
        // bridge threads, which the thread-reuse test must not share.
        let connector = ControlledSSHConnector(stall: stall)
        let registration = try await SSHTransportRegistration.register(
            GitKitSSHTransportProvider(connect: connector.connect))
        defer { registration.unregister() }
        let fixture = try await PushFixture.make(remote: "ssh://git@stalled.invalid/repo.git")
        defer { fixture.remove() }
        let watchdog = FixtureWatchdog(seconds: 10, rescue: connector.releaseAll)

        let push = Task { try await fixture.push(through: boundary) }
        #expect(await signalled(connector.blocked))
        let (metadata, queued) = fixture.queueCurrentBranchRead()
        #expect(await signalled(queued))

        let start = ContinuousClock.now
        push.cancel()
        if stall == .connectSucceedsAfterCancel { connector.completeConnect() }
        await #expect(throws: CancellationError.self) { try await push.value }
        let branch = try await metadata.value
        let elapsed = ContinuousClock.now - start

        #expect(branch == "main")
        #expect(elapsed < .seconds(2))
        let sessions = connector.openedSessions
        switch stall {
        case .read, .write:
            // The bridge aborted the stalled wait; libgit2 then closed the channel as it unwound.
            #expect(sessions.count == 1)
            #expect(sessions.allSatisfy { $0.aborted && $0.closed })
        case .connect:
            #expect(sessions.isEmpty)
        case .connectSucceedsAfterCancel:
            // Never handed to libgit2: the bridge's discard handler closed it.
            #expect(sessions.count == 1)
            #expect(sessions.allSatisfy { $0.closed })
        }
        #expect(watchdog.disarm() == false)
    }

    // Real SSHKit over loopback. Gated off Windows like SSHKit's own handshake tests: a
    // client-side `NIOSSHHandler` traps in swift-nio-ssh's CSPRNG there (see Docs/SSH.md).
    #if !os(Windows)
    @Test("cancelling a push whose SSH handshake stalls closes the socket and releases the libgit2 turn",
          arguments: Boundary.allCases)
    func stalledHandshake(boundary: Boundary) async throws {
        let peer = try await SilentSSHPeer.start()
        defer { Task { try? await peer.shutdown() } }
        let root = PushFixture.newRoot()
        let registration = try await SSHTransportRegistration.register(
            GitKitSSHTransportProvider(sshConfigPath: try PushFixture.writeSSHConfig(in: root)))
        defer { registration.unregister() }
        let fixture = try await PushFixture.make(remote: "ssh://git@127.0.0.1:\(peer.port)/repo.git", root: root)
        defer { fixture.remove() }
        let watchdog = FixtureWatchdog(seconds: 15, rescue: peer.dropConnections)

        let push = Task { try await fixture.push(through: boundary) }
        #expect(await signalled(peer.accepted))
        let (metadata, queued) = fixture.queueCurrentBranchRead()
        #expect(await signalled(queued))

        let start = ContinuousClock.now
        push.cancel()
        await #expect(throws: CancellationError.self) { try await push.value }
        let branch = try await metadata.value
        let elapsed = ContinuousClock.now - start

        #expect(branch == "main")
        #expect(elapsed < .seconds(5))
        #expect(await signalled(peer.closed, timeout: 5))
        #expect(watchdog.disarm() == false)
    }
    #endif
}

/// A repository with one commit on `main` and an `origin` remote, pushed through the registered
/// SSH transport.
private struct PushFixture: Sendable {
    let root: URL
    let repository: URL
    let shell: Shell

    static func newRoot() -> URL {
        TestTemporaryDirectory.root.appendingPathComponent("GitKitSSHCancellation-\(UUID().uuidString)")
    }

    static func make(remote: String, root: URL = newRoot()) async throws -> PushFixture {
        let repository = root.appendingPathComponent("work")
        try FileManager.default.createDirectory(at: repository, withIntermediateDirectories: true)
        let shell = Shell(environment: Environment(
            variables: ["HOME": root.path, "GIT_CONFIG_NOSYSTEM": "1"], workingDirectory: repository.path))
        let fixture = PushFixture(root: root, repository: repository, shell: shell)
        try await GitRepositoryOperation.run(credentials: nil, shell: shell) { _ in
            let created = try Repository.initialize(at: repository, initialBranch: "main")
            try created.addRemote(name: "origin", remote: remote)
        }
        let config = try FileHandle(forWritingTo: repository.appendingPathComponent(".git/config"))
        try config.seekToEnd()
        try config.write(contentsOf: Data("[user]\n\tname = Test\n\temail = test@example.com\n".utf8))
        try config.close()
        try await shell.withCurrent {
            _ = try await GitClient(workingDirectory: repository).commit(
                message: "init", author: GitSignature(name: "Test", email: "test@example.com"), allowEmpty: true)
        }
        return fixture
    }

    func push(through boundary: GitKitSSHCancellationTests.Boundary) async throws {
        switch boundary {
        case .repositoryOperation:
            try await GitRepositoryOperation.run(credentials: nil, shell: shell) { operation in
                try operation.withRepository(at: repository) { repository in
                    try repository.push(
                        remote: "origin", refspec: "refs/heads/main:refs/heads/main", setUpstream: false,
                        progress: { _ in })
                }
            }
        case .gitClient:
            try await shell.withCurrent {
                try await GitClient(workingDirectory: repository)
                    .push(remote: "origin", refspec: "refs/heads/main", setUpstream: false)
            }
        }
    }

    /// Starts an unrelated operation that opens the repository from its path and reads its
    /// branch. The returned semaphore is signalled once it has queued for the libgit2 turn.
    ///
    /// It runs with its own `HOME`, so its libgit2 options snapshot is incompatible with the
    /// push's: matching snapshots share a turn, and a read that joined the push would prove
    /// nothing about the push releasing it.
    func queueCurrentBranchRead() -> (Task<String?, any Error>, DispatchSemaphore) {
        let queued = DispatchSemaphore(value: 0)
        let latch: @Sendable () -> Void = { queued.signal() }
        let otherHome = root.appendingPathComponent("other-home")
        let readerShell = Shell(environment: Environment(
            variables: ["HOME": otherHome.path, "GIT_CONFIG_NOSYSTEM": "1"], workingDirectory: repository.path))
        let task = Task {
            try FileManager.default.createDirectory(at: otherHome, withIntermediateDirectories: true)
            return try await Libgit2Turnstile.$queuedLatch.withValue(latch) {
                try await GitRepositoryOperation.run(credentials: nil, shell: readerShell) { operation in
                    try operation.withRepository(at: repository) { try $0.currentBranch() }
                }
            }
        }
        return (task, queued)
    }

    /// An `ssh_config` that keeps the user's own keys, known hosts and config out of the test.
    static func writeSSHConfig(in root: URL) throws -> String {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let path = root.appendingPathComponent("ssh_config").path
        try """
            Host *
                IdentityFile \(root.appendingPathComponent("no_such_identity").path)
                IdentitiesOnly yes
                UserKnownHostsFile \(root.appendingPathComponent("known_hosts").path)
                StrictHostKeyChecking yes

            """.write(toFile: path, atomically: true, encoding: .utf8)
        return path
    }

    func remove() {
        try? FileManager.default.removeItem(at: root)
    }
}
