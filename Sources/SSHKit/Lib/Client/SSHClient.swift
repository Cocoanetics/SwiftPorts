import Foundation
import NIOCore
import NIOPosix
import NIOSSH
import ShellKit

/// An in-process, OpenSSH-compatible SSH client connection: TCP connect, host-key verification
/// against `known_hosts`, and public-key user authentication, on mainline `apple/swift-nio-ssh`
/// (issue #112). `exec(_:)` opens a remote command's exec channel — stdin/stdout/stderr as async
/// byte streams, plus the exit status.
///
/// `connect(...)` returns once the TCP connection is up and host-key verification has resolved
/// (so a bad host key fails here, immediately, the way real `ssh` aborts before user auth even
/// starts). Authentication itself completes lazily: an exhausted-identities failure surfaces the
/// first time `exec(_:)` is called, mirroring `ssh(1)`'s `Permission denied (publickey).` /
/// exit 255 (`sshconnect2.c` line 543).
public final class SSHClient: @unchecked Sendable {
    private static let shutdownQueue = DispatchQueue(label: "SSHKit.SSHClient.shutdown")

    private let channel: Channel
    private let eventLoopGroup: EventLoopGroup
    private let hostKeyVerifier: SSHHostKeyVerifier
    private let authDelegate: SSHPublicKeyAuthenticationDelegate
    private let username: String
    private let host: String
    private let lifecycleLock = NSLock()
    private var closeStarted = false
    private var synchronousShutdownError: Error?
    private let onGroupShutdown: (@Sendable () -> Void)?

    /// Test seam: called once a connection's event-loop group has shut down, on every path —
    /// failed or cancelled `connect`, `close()`, `closeSynchronously()` and `deinit`. Captured
    /// when `connect` starts.
    @TaskLocal static var eventLoopGroupShutdownObserver: (@Sendable () -> Void)?

    /// Test seam: awaited when opening a session channel fails, before the error is mapped — so
    /// a test can let a concurrent `close()` finish shutting the event loop down first.
    @TaskLocal static var sessionOpenFailureObserver: (@Sendable () async -> Void)?

    private init(
        channel: Channel,
        eventLoopGroup: EventLoopGroup,
        hostKeyVerifier: SSHHostKeyVerifier,
        authDelegate: SSHPublicKeyAuthenticationDelegate,
        username: String,
        host: String,
        onGroupShutdown: (@Sendable () -> Void)?
    ) {
        self.channel = channel
        self.eventLoopGroup = eventLoopGroup
        self.hostKeyVerifier = hostKeyVerifier
        self.authDelegate = authDelegate
        self.username = username
        self.host = host
        self.onGroupShutdown = onGroupShutdown
    }

    deinit {
        // A caller may abandon a connected client without calling `close()`. Closing here makes
        // the channel's teardown callback settle every connect-time promise before the event-loop
        // group goes away; the callback form never blocks this (possibly event-loop) thread.
        guard self.beginClose() else { return }
        self.channel.close(promise: nil)
        self.channel.closeFuture.whenComplete { [eventLoopGroup, onGroupShutdown] _ in
            eventLoopGroup.shutdownGracefully(queue: SSHClient.shutdownQueue) { _ in onGroupShutdown?() }
        }
    }

    /// Connects with identities already decrypted (e.g. `GitKitSSH`'s non-interactive callers,
    /// which load every available identity up front via `IdentityLoader.loadAvailable`).
    public static func connect(
        host: String,
        port: Int,
        username: String,
        identities: [NIOSSHPrivateKey],
        knownHosts: KnownHostsStore,
        userKnownHostsFilePath: String? = nil,
        strictHostKeyChecking: SSHStrictHostKeyChecking = .ask
    ) async throws -> SSHClient {
        try await self.connect(
            host: host,
            port: port,
            username: username,
            knownHosts: knownHosts,
            userKnownHostsFilePath: userKnownHostsFilePath,
            strictHostKeyChecking: strictHostKeyChecking
        ) { exhaustedPromise in
            SSHPublicKeyAuthenticationDelegate(username: username, identities: identities, exhaustedPromise: exhaustedPromise)
        }
    }

    /// Connects with `identityFiles` decrypted lazily, one at a time, only once the authentication
    /// delegate is actually ready to offer the next one — which never happens before host-key
    /// verification (or even the TCP connection) succeeds, and never for an identity past the one
    /// that authenticates. Matches `ssh(1)`'s own `pubkey_prepare`/`userauth_pubkey` timing
    /// (`sshconnect2.c`): unlike the `identities:` overload above, a passphrase prompt here can
    /// never happen for an unreachable host, a rejected host key, or an identity the connection
    /// never actually needed to try (issue #115).
    public static func connect(
        host: String,
        port: Int,
        username: String,
        identityFiles: [String],
        passphrasePrompt: @escaping IdentityLoader.PassphrasePrompt = SSHPassphrasePrompt.readFromTTY(path:),
        knownHosts: KnownHostsStore,
        userKnownHostsFilePath: String? = nil,
        strictHostKeyChecking: SSHStrictHostKeyChecking = .ask
    ) async throws -> SSHClient {
        let identitySource = SSHLazyIdentitySource(paths: identityFiles, passphrasePrompt: passphrasePrompt)
        return try await self.connect(
            host: host,
            port: port,
            username: username,
            knownHosts: knownHosts,
            userKnownHostsFilePath: userKnownHostsFilePath,
            strictHostKeyChecking: strictHostKeyChecking
        ) { exhaustedPromise in
            SSHPublicKeyAuthenticationDelegate(username: username, identitySource: identitySource, exhaustedPromise: exhaustedPromise)
        }
    }

    /// Everything shared by both `connect` overloads above, parameterized only by how the
    /// authentication delegate gets its identities.
    private static func connect(
        host: String,
        port: Int,
        username: String,
        knownHosts: KnownHostsStore,
        userKnownHostsFilePath: String?,
        strictHostKeyChecking: SSHStrictHostKeyChecking,
        makeAuthDelegate: (EventLoopPromise<Void>) -> SSHPublicKeyAuthenticationDelegate
    ) async throws -> SSHClient {
        // Every other network access in an embedding shell goes through its sandbox's URL gate
        // (`gh`, `curl`, `git clone`'s source URL); an SSH connection must too, or an embedder's
        // network policy never sees `ssh` sessions or GitKitSSH fetches and pushes (issue #122).
        // Checked before any event loop or socket exists; a no-op when no sandbox is bound (the
        // standalone `ssh`).
        try await Shell.authorize(self.networkAuthorizationURL(host: host, port: port))
        try Task.checkCancellation()

        let onGroupShutdown = Self.eventLoopGroupShutdownObserver
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let completionPromise = group.next().makePromise(of: Void.self)
        let exhaustedPromise = group.next().makePromise(of: Void.self)
        let attempt = SSHConnectionAttempt()

        do {
            let hostKeyVerifier = SSHHostKeyVerifier(
                host: host,
                port: port,
                knownHosts: knownHosts,
                userKnownHostsFilePath: userKnownHostsFilePath,
                policy: strictHostKeyChecking,
                completionPromise: completionPromise
            )
            let authDelegate = makeAuthDelegate(exhaustedPromise)

            let bootstrap = ClientBootstrap(group: group)
                .channelInitializer { channel in
                    channel.eventLoop.makeCompletedFuture {
                        guard attempt.adopt(channel) else { throw CancellationError() }
                        let sshHandler = NIOSSHHandler(
                            role: .client(.init(userAuthDelegate: authDelegate, serverAuthDelegate: hostKeyVerifier)),
                            allocator: channel.allocator,
                            inboundChildChannelInitializer: nil
                        )
                        try channel.pipeline.syncOperations.addHandler(sshHandler)
                    }
                }

            // Cancellation closes the socket: an in-flight TCP connect fails at once, and one
            // that completes after cancellation won is closed rather than handed back.
            let channel = try await bootstrap.connect(host: host, port: port)
                .get(tearingDownOnCancel: attempt.cancel)

            // swift-nio-ssh 0.15.0 never closes the connection on its own once identities are
            // exhausted (see the note on `SSHPublicKeyAuthenticationDelegate`) — close it ourselves
            // so the connection doesn't hang open forever even if `exec(_:)` is never called.
            authDelegate.exhaustedPromise.futureResult.whenSuccess { _ in
                channel.close(promise: nil)
            }

            // If the peer disconnects or negotiation fails before `validateHostKey` ever runs,
            // nothing else resolves `completionPromise` — without this, awaiting it below would
            // hang forever instead of surfacing the connection's actual failure.
            channel.closeFuture.whenComplete { _ in
                completionPromise.fail(SSHClientChannelError.connectionClosedBeforeHostKeyVerification)
                exhaustedPromise.fail(SSHClientChannelError.connectionClosed)
            }

            do {
                // A stalled handshake ends when cancellation closes the socket: the close
                // callback above then fails `completionPromise`.
                try await completionPromise.futureResult.get(tearingDownOnCancel: attempt.cancel)
            } catch {
                try? await channel.close().get()
                if Task.isCancelled {
                    throw CancellationError()
                }
                throw error
            }

            if let pending = hostKeyVerifier.pendingPersist, let path = userKnownHostsFilePath {
                try? await KnownHostsStore.appendToFile(pending, path: path)
            }

            return SSHClient(
                channel: channel,
                eventLoopGroup: group,
                hostKeyVerifier: hostKeyVerifier,
                authDelegate: authDelegate,
                username: username,
                host: host,
                onGroupShutdown: onGroupShutdown
            )
        } catch {
            completionPromise.fail(error)
            exhaustedPromise.fail(error)
            try? await self.shutdown(group, onGroupShutdown)
            if Task.isCancelled {
                throw CancellationError()
            }
            throw error
        }
    }

    /// The destination as the sandbox gate sees it: `ssh://host:port`, bracketing an IPv6 literal
    /// and percent-encoding anything a URL host can't carry verbatim (an IPv6 zone index, stray
    /// spaces), so `URL.host` decodes back to exactly the host being dialled. An empty host yields
    /// a host-less URL, which ShellKit's gates deny.
    static func networkAuthorizationURL(host: String, port: Int) -> URL {
        let authority = host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host
        let encoded = authority.addingPercentEncoding(withAllowedCharacters: .urlHostAllowed) ?? authority
        guard let url = URL(string: "ssh://\(encoded):\(port)") else {
            // Unreachable after the encoding above; still fail closed rather than skip the gate.
            return URL(fileURLWithPath: "/dev/null/unauthorizable-ssh-destination")
        }
        return url
    }

    /// Runs `command` as a single remote exec channel (RFC 4254 §6.5) — the SSH equivalent of
    /// `ssh host command`. `pseudoTerminal`, when non-`nil`, sends a `pty-req` first (`ssh -t host
    /// command`); its `wantReply` is ignored — this port always requests one, matching
    /// `client_session2_setup`'s own `channel_request_start(ssh, id, "pty-req", 1)`.
    /// `pseudoTerminalRequired` controls what a rejected `pty-req` does: see
    /// `requestPseudoTerminal(_:required:on:handler:)`.
    public func exec(
        _ command: String,
        pseudoTerminal: SSHChannelRequestEvent.PseudoTerminalRequest? = nil,
        pseudoTerminalRequired: Bool = false
    ) async throws -> SSHExecChannel {
        let session = try await self.openSessionChannel()
        var pseudoTerminalAllocated = false
        if let pseudoTerminal {
            do {
                pseudoTerminalAllocated = try await self.requestPseudoTerminal(
                    pseudoTerminal, required: pseudoTerminalRequired, on: session.channel, handler: session.handler)
            } catch {
                try? self.whileOpen { session.channel.close(promise: nil) }
                throw error
            }
        }
        try await self.waitAbortingOnCancel(self.whileOpen {
            session.channel.triggerUserOutboundEvent(
                SSHChannelRequestEvent.ExecRequest(command: command, wantReply: false))
        })
        return session.makeExecChannel(hasPseudoTerminal: pseudoTerminalAllocated)
    }

    /// Requests the authenticated user's login shell (RFC 4254 §6.5) — the SSH equivalent of
    /// plain `ssh host` with no command. `pseudoTerminal`/`pseudoTerminalRequired` behave as in
    /// `exec(_:pseudoTerminal:pseudoTerminalRequired:)`.
    public func shell(
        pseudoTerminal: SSHChannelRequestEvent.PseudoTerminalRequest? = nil,
        pseudoTerminalRequired: Bool = false
    ) async throws -> SSHExecChannel {
        let session = try await self.openSessionChannel()
        var pseudoTerminalAllocated = false
        if let pseudoTerminal {
            do {
                pseudoTerminalAllocated = try await self.requestPseudoTerminal(
                    pseudoTerminal, required: pseudoTerminalRequired, on: session.channel, handler: session.handler)
            } catch {
                try? self.whileOpen { session.channel.close(promise: nil) }
                throw error
            }
        }
        try await self.waitAbortingOnCancel(self.whileOpen {
            session.channel.triggerUserOutboundEvent(SSHChannelRequestEvent.ShellRequest(wantReply: false))
        })
        return session.makeExecChannel(hasPseudoTerminal: pseudoTerminalAllocated)
    }

    /// The pieces common to opening any session channel, before the final request (`pty-req`,
    /// `exec`, `shell`) that gives it a purpose. `makeExecChannel` defers building the
    /// `SSHExecChannel` until the caller knows whether a PTY actually ended up allocated.
    private struct PendingSessionChannel {
        let channel: Channel
        let connection: Channel
        let handler: SSHExecChannelHandler
        let stdout: AsyncStream<[UInt8]>
        let stderr: AsyncStream<[UInt8]>
        let exitStatusPromise: EventLoopPromise<Int32>

        func makeExecChannel(hasPseudoTerminal: Bool) -> SSHExecChannel {
            SSHExecChannel(
                channel: self.channel,
                stdout: self.stdout,
                stderr: self.stderr,
                exitStatusPromise: self.exitStatusPromise,
                connection: self.connection,
                hasPseudoTerminal: hasPseudoTerminal)
        }
    }

    /// Opens a session channel (RFC 4254 §6.1) and installs its `SSHExecChannelHandler`, shared by
    /// `exec(_:pseudoTerminal:)` and `shell(pseudoTerminal:)` — everything up to the final
    /// request (`exec`/`shell`) that distinguishes them.
    private func openSessionChannel() async throws -> PendingSessionChannel {
        let (stdout, stdoutContinuation) = AsyncStream<[UInt8]>.makeStream()
        let (stderr, stderrContinuation) = AsyncStream<[UInt8]>.makeStream()

        // Everything that schedules onto the event loop starts under the lifecycle lock, before
        // `close()` can shut that loop down. Both promises below are settled by callbacks on the
        // loop — which run before this task resumes, and before the group finishes shutting down
        // — never from the Swift executor afterwards, where a concurrent `close()` could already
        // have stopped the loop (a dropped completion, then NIO's leaking-promise trap).
        let (channelFuture, handler, exitStatusPromise) = try self.whileOpen {
            let exitStatusPromise = self.channel.eventLoop.makePromise(of: Int32.self)
            let handler = SSHExecChannelHandler(
                stdoutContinuation: stdoutContinuation,
                stderrContinuation: stderrContinuation,
                exitStatusPromise: exitStatusPromise
            )

            // Chained entirely in NIOSSHHandler-returning future below the final `.get()`, since
            // `NIOSSHHandler` is explicitly not `Sendable` and can't cross the `await` boundary itself.
            let channelFuture = self.channel.pipeline.handler(type: NIOSSHHandler.self)
                .flatMap { sshHandler -> EventLoopFuture<Channel> in
                    let channelPromise = self.channel.eventLoop.makePromise(of: Channel.self)
                    sshHandler.createChannel(channelPromise, channelType: .session) { childChannel, channelType in
                        guard channelType == .session else {
                            return childChannel.eventLoop.makeFailedFuture(SSHClientChannelError.unexpectedChannelType)
                        }
                        return childChannel.eventLoop.makeCompletedFuture {
                            try childChannel.pipeline.syncOperations.addHandler(handler)
                        }
                    }
                    // swift-nio-ssh 0.15.0 never resolves `channelPromise` on its own once identities are
                    // exhausted (see the note on `SSHPublicKeyAuthenticationDelegate`) — without this,
                    // `channelPromise` leaks (and traps, in debug builds) instead of failing. Resolving the
                    // same promise twice is safe: `EventLoopPromise` only honors the first call.
                    self.authDelegate.exhaustedPromise.futureResult.whenSuccess {
                        channelPromise.fail(SSHClientChannelError.authenticationExhausted)
                    }
                    return channelPromise.futureResult
                }
            channelFuture.whenComplete { [authDelegate = self.authDelegate] result in
                switch result {
                case .success:
                    // A successfully opened session proves authentication completed. Settle the
                    // exhaustion signal with a failure so its `whenSuccess` teardown hooks stay
                    // dormant and the promise cannot remain pending until deallocation. The
                    // installed handler now owns `exitStatusPromise`.
                    authDelegate.exhaustedPromise.fail(SSHClientChannelError.authenticationCompleted)
                case .failure(let error):
                    // `handler` (and the `exitStatusPromise` it owns) never got installed on any
                    // pipeline, so nothing else will ever fulfill it — fail it here instead of leaking.
                    exitStatusPromise.fail(error)
                }
            }
            return (channelFuture, handler, exitStatusPromise)
        }

        let childChannel: Channel
        do {
            // A stalled authentication or channel open ends when cancellation closes the
            // connection: NIOSSH then fails every pending channel creation.
            childChannel = try await self.waitAbortingOnCancel(channelFuture)
        } catch {
            await Self.sessionOpenFailureObserver?()
            if error is CancellationError { throw error }
            throw self.faithfulError(for: error)
        }

        return PendingSessionChannel(
            channel: childChannel, connection: self.channel, handler: handler, stdout: stdout, stderr: stderr,
            exitStatusPromise: exitStatusPromise)
    }

    /// Sends a `pty-req` and waits for the peer's `SSH_MSG_CHANNEL_SUCCESS`/`_FAILURE`, matching
    /// `client_session2_setup`'s `channel_request_start(ssh, id, "pty-req", 1)` +
    /// `client_expect_confirm(ssh, id, "PTY allocation", CONFIRM_TTY)` (`clientloop.c`). Returns
    /// whether the PTY was actually allocated.
    ///
    /// A `CHANNEL_FAILURE` reply only throws `SSHClientChannelError.pseudoTerminalRequestFailed`
    /// when `required` is `true` — the explicit-`-t` case, where `client_status_confirm` elevates
    /// `CONFIRM_TTY` to `CONFIRM_CLOSE` and the whole connection is `fatal()`'d. Otherwise (a PTY
    /// only requested automatically) a rejection is silent: the caller's subsequent `shell`/`exec`
    /// request still proceeds on this same channel, without a PTY — `client_status_confirm`'s own
    /// non-fatal path just calls `leave_raw_mode(0)` and carries on.
    private func requestPseudoTerminal(
        _ request: SSHChannelRequestEvent.PseudoTerminalRequest,
        required: Bool,
        on channel: Channel,
        handler: SSHExecChannelHandler
    ) async throws -> Bool {
        var request = request
        request.wantReply = true
        // The handler owns `replyPromise` once armed, and fails it when the channel goes inactive.
        let (replyPromise, armed) = try self.whileOpen {
            let replyPromise = channel.eventLoop.makePromise(of: Bool.self)
            return (replyPromise, channel.eventLoop.submit { handler.expectReply(replyPromise) })
        }
        try await self.waitAbortingOnCancel(armed)
        try await self.waitAbortingOnCancel(self.whileOpen { channel.triggerUserOutboundEvent(request) })
        let accepted = try await self.waitAbortingOnCancel(replyPromise.futureResult)
        if !accepted && required {
            throw SSHClientChannelError.pseudoTerminalRequestFailed
        }
        return accepted
    }

    /// Waits for `future`, a step of this connection's session setup. Cancellation closes the
    /// connection, which settles it, and then surfaces as `CancellationError`.
    private func waitAbortingOnCancel<T: Sendable>(_ future: EventLoopFuture<T>) async throws -> T {
        do {
            return try await future.get(tearingDownOnCancel: { self.abort() })
        } catch {
            if Task.isCancelled { throw CancellationError() }
            throw error
        }
    }

    /// Closes the connection.
    public func close() async throws {
        guard self.beginClose() else { return }
        do {
            try await self.channel.close().get()
        } catch ChannelError.alreadyClosed {
            // Already torn down — e.g. by the auth-exhaustion workaround on `connect`/`exec`, by
            // the peer, or by a cancelled wait. Not an error a caller should see; fall through to
            // shut down the group.
        } catch {
            try? await Self.shutdown(self.eventLoopGroup, self.onGroupShutdown)
            throw error
        }
        try await Self.shutdown(self.eventLoopGroup, self.onGroupShutdown)
    }

    /// Requests the connection's closure without waiting for it, settling every exec channel's
    /// pending write and exit-status wait. Safe from any thread, including a task-cancellation
    /// handler; the event-loop group still needs `close()`/`closeSynchronously()` (or `deinit`).
    @_spi(GitKitSSH)
    public func abort() {
        // Once `close()` has begun it closes the channel itself, and its event loop may already
        // be gone.
        try? self.whileOpen { self.channel.close(promise: nil) }
    }

    /// Starts `body`'s event-loop work only while `close()` (or `closeSynchronously()`/`deinit`)
    /// has not begun, holding the lifecycle lock so it cannot begin meanwhile. Work registered
    /// this way settles on the loop before the group's shutdown completes; work started after
    /// shutdown would be dropped, leaking its promises.
    private func whileOpen<T>(_ body: () throws -> T) throws -> T {
        self.lifecycleLock.lock()
        defer { self.lifecycleLock.unlock() }
        guard !self.closeStarted else { throw ChannelError.ioOnClosedChannel }
        return try body()
    }

    /// Synchronous teardown for GitKit's synchronous libgit2 transport callback. NIO expressly
    /// permits blocking future waits away from an EventLoop; keeping both waits here avoids a
    /// Swift-concurrency continuation during the bridge's final close.
    @_spi(GitKitSSH)
    public func closeSynchronously() throws {
        precondition(!self.channel.eventLoop.inEventLoop, "SSHClient.closeSynchronously() must not run on an EventLoop")
        guard self.beginClose() else { return }
        var closeError: Error?
        do {
            try self.channel.close().wait()
        } catch ChannelError.alreadyClosed {
            // The peer, the authentication-exhaustion workaround or `abort()` already closed it.
        } catch {
            closeError = error
        }
        let shutdownComplete = DispatchSemaphore(value: 0)
        self.eventLoopGroup.shutdownGracefully(queue: Self.shutdownQueue) { error in
            self.lifecycleLock.lock()
            self.synchronousShutdownError = error
            self.lifecycleLock.unlock()
            self.onGroupShutdown?()
            shutdownComplete.signal()
        }
        shutdownComplete.wait()
        self.lifecycleLock.lock()
        let shutdownError = self.synchronousShutdownError
        self.lifecycleLock.unlock()
        if let error = closeError ?? shutdownError {
            throw error
        }
    }

    private func beginClose() -> Bool {
        self.lifecycleLock.lock()
        defer { self.lifecycleLock.unlock() }
        guard !self.closeStarted else { return false }
        self.closeStarted = true
        return true
    }

    /// NIO's convenience async shutdown overload delivers through the global dispatch queue,
    /// which may itself be occupied by cooperative-pool workers. Use an independent serial queue
    /// so both ordinary async teardown and GitKitSSH's saturated-pool path can make progress.
    private static func shutdown(_ group: EventLoopGroup, _ onShutdown: (@Sendable () -> Void)?) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            group.shutdownGracefully(queue: Self.shutdownQueue) { error in
                onShutdown?()
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume()
                }
            }
        }
    }

    /// Translates a generic NIOSSH connection-teardown error into the OpenSSH-exact error for
    /// whichever specific cause (host key or exhausted identities) actually produced it.
    private func faithfulError(for error: Error) -> Error {
        if let hostKeyError = self.hostKeyVerifier.lastError {
            return hostKeyError
        }
        if self.authDelegate.exhausted {
            return SSHError.permissionDenied(user: self.username, host: self.host, methods: ["publickey"])
        }
        return error
    }
}
