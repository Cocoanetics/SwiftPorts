# SSH

## ssh-keygen (issue #167)

`SSHKeygenCommand` and the `ssh-keygen` executable implement Ed25519 and
ECDSA (P-256/384/521) key generation, `-y` public-key extraction, `-l`
SHA256 fingerprints, and `-Y sign`, `verify`, `find-principals` and
`check-novalidate`. `SwiftPortsCommands.argumentParserCommands` registers
the command for embedded shells. Key and message paths, allowed signers,
revocations and signature files pass through ShellKit resolution and
authorization. SwiftGit recognizes registered verifier commands before
probing host PATH, and passes virtual signature paths and working directories
to the launcher's embedded command dispatcher.

The fidelity reference remains **openssh-portable@73c1399**. Sources read
for this implementation:

- [`ssh-keygen.c`](https://github.com/openssh/openssh-portable/blob/73c1399/ssh-keygen.c):
  `sign_one`, `sig_sign`, `sig_verify`, `sig_find_principals`,
  `sig_process_opts`, `load_sign_key`, `confirm_overwrite` and key generation
  in `main`. Signing chatter goes to stderr, key-generation chatter to
  stdout, and overwrite prompts to stdout. Verification results, including
  `Could not verify signature.`, go to stdout. Missing principals are
  diagnosed on stderr. Missing required arguments exit 1; failed `-Y`
  operations return -1 from main (255).
- [`sshsig.c`](https://github.com/openssh/openssh-portable/blob/73c1399/sshsig.c)
  and [`PROTOCOL.sshsig`](https://github.com/openssh/openssh-portable/blob/73c1399/PROTOCOL.sshsig):
  SHA512 signing, SHA256/SHA512 verification, version <= 1, exact namespace
  matching, ignored reserved bytes, SSH-encoded signatures and 70-column
  armor (`sshbuf_dtob64`). The first eligible allowed-signers line wins;
  `find-principals` splits that line's principal list into separate lines.
  Namespace and principal patterns support `*`, `?` and negation. Validity
  bounds are inclusive (`time < valid-after` and `time > valid-before`
  reject). Times accept date, minute or second precision, local or `Z` UTC.
- [`sshkey.c`](https://github.com/openssh/openssh-portable/blob/73c1399/sshkey.c)
  and [`PROTOCOL.key`](https://github.com/openssh/openssh-portable/blob/73c1399/PROTOCOL.key):
  `openssh-key-v1`, equal random checkints, public and private key material,
  comment and sequential padding; bcrypt with 32 rounds and aes256-ctr for
  encrypted output. Private files have mode 0600, public files 0644.
  SHA256 fingerprints and the 17-by-9 randomart walk match the system tool.

Scope is deliberately limited to the issue's key-file operations. RSA,
certificates, FIDO, agent signing (`-U`), additional keygen modes and signing
`-O` options are unsupported. Verification accepts `-O verify-time=…`.
`cert-authority` lines are diagnosed and cannot authorize a signature.
Plain public-key revocations are supported; binary KRLs fail closed with
an unsupported diagnostic. On Apple platforms CryptoKit may randomize
Ed25519 signatures, so tests assert cross-verification there and deterministic
byte equality on the BoringSSL implementation elsewhere.

Portable fixtures `id_*_test.sig` were produced from the existing fixture
keys with system OpenSSH, namespace `git`, and payload
`SwiftPorts SSHSIG fixture\n`. Tests cover all four curves, encrypted and
unencrypted generated-key loading by OpenSSH and IdentityLoader, randomart,
both signature directions, a system `git commit -S` signature, validity
boundaries and revocations. The embedded Git regression uses an empty PATH,
a mapped sandbox, registered commands, and an external-process deny launcher.
It checks an allowed signer, unknown signer, modified tag and revoked key.

In-process, OpenSSH-compatible SSH client on mainline
[apple/swift-nio-ssh](https://github.com/apple/swift-nio-ssh). Issue
[#111](https://github.com/Cocoanetics/SwiftPorts/issues/111)'s Phase 1:
`SSHKit` plus the non-interactive `SSHCommand`/`ssh` face. Phase 2
([#113](https://github.com/Cocoanetics/SwiftPorts/issues/113)): `GitKitSSH`,
an in-process SSH transport for GitKit built on `SSHKit` — see
[GitKitSSH](#gitkitssh-issue-113) below. Phase 3
([#115](https://github.com/Cocoanetics/SwiftPorts/issues/115)): interactive
sessions (PTY allocation, the shell channel, `SIGWINCH`/window-change, local
raw-terminal mode) and encrypted `openssh-key-v1` identities — see
[Phase 3](#phase-3-interactive-sessions--encrypted-keys-issue-115) below.

## Supplied identities, ssh-agent server and external SSHSIG (issue #349)

SSHKit keeps no Keychain code. A host hands it keys in one of two shapes.

**Supplied identities, in process.** An `SSHIdentityProvider` is
`@Sendable (host) async throws -> [SSHPrivateKey]`. It is asked once per
connection, with the host as the caller named it (the `ssh_config` `Host`
alias, before `HostName`). It can return, for example, a P-256 key read from a
`kSecClassKey` item at connect time, through `SSHPrivateKey(p256Key:comment:)`.
mainline swift-nio-ssh then signs with `NIOSSHPrivateKey(p256Key:)` unchanged.
The provider is accepted in these places:

- `SSHClient.connect(host:…configPath:…identityProvider:)`, also used by LFS
  authentication;
- `GitKitSSH.install(sshConfigPath:identityProvider:)` /
  `GitKitSSHTransportProvider(sshConfigPath:identityProvider:)`;
- the `ssh` port, through the task-local `SSHExecutable.identityProvider` that
  an embedding host binds around the command.

The lazy `SSHClient.connect(…identities:identitiesOnly:identityFiles:…)`
takes them directly.

Supplied keys are ordered as `sshconnect2.c`'s `pubkey_prepare` orders agent
keys. Supplied keys whose public key an `IdentityFile` names come first (that
file is dropped), then the other supplied keys, each group in the given order,
then the remaining files. An `IdentityFile`'s public key comes from
`file.pub`, a public key line, or the private file's public section. With
`IdentitiesOnly yes`, only supplied keys that match an `IdentityFile` are
offered.

**External identities, for OpenSSH.** An `SSHExternalIdentity` has a P-256
public key and a comment, and `sign(data)` returns an `SSHExternalSignature`:
raw r‖s, or the X9.62 DER that
`SecKeyCreateSignature(.ecdsaSignatureMessageX962SHA256)` returns. The private
key never enters SSHKit. `InMemorySSHExternalIdentity` is for tests. Two APIs
take these identities:

- `SSHAgentServer`, a read-only `ssh-agent` (draft-miller-ssh-agent, OpenSSH
  `PROTOCOL.agent`) on a Unix socket the caller names, for `/usr/bin/ssh`,
  system git, SwiftPM and Xcode through `SSH_AUTH_SOCK` / `IdentityAgent`;
- `SSHSignature(signing:namespace:identity:)`, which follows `sshsig.c`'s
  `sshsig_sign_message` with an agent signer, as `ssh-keygen -Y sign -f key.pub`
  signs through an agent: SHA-512 message hash. The existing `verify` checks
  P-256 SSHSIG from the real tool.

```swift
let agent = try await SSHAgentServer.start(socketPath: socketPath) { try await host.identities() }
// SSH_AUTH_SOCK=socketPath ssh-add -L / ssh / ssh-keygen -Y sign -f key.pub …
await agent.stop()
```

Agent behaviour follows [`ssh-agent.c`](https://github.com/openssh/openssh-portable/blob/73c1399/ssh-agent.c):

- `SSH_AGENTC_REQUEST_IDENTITIES` answers `SSH_AGENT_IDENTITIES_ANSWER`. The
  identities closure is asked on every request.
- `SSH_AGENTC_SIGN_REQUEST` answers `SSH_AGENT_SIGN_RESPONSE` with an
  `ecdsa-sha2-nistp256` signature (RFC 5656 §3.1.2: mpint r, mpint s). The
  `SSH_AGENT_RSA_SHA2_*` flags are ignored, as `agent_decode_alg` ignores them
  for ECDSA. A malformed request, an unknown key or a failed signature answers
  `SSH_AGENT_FAILURE`.
- Every other message, adding or removing keys, lock and extensions included,
  answers `SSH_AGENT_FAILURE` and keeps the connection open.
- `process_message` framing: nothing is parsed until 5 bytes have arrived. A
  length over `AGENT_MAX_LEN` (256 KiB), or an empty message, closes the
  connection.
- `handle_socket_read`: a peer whose `getpeereid` uid is neither 0 nor the
  agent's own is disconnected. Darwin reads that uid with `LOCAL_PEERCRED`,
  Linux and Android with `SO_PEERCRED`.

The socket hygiene comes from the issue rather than from `ssh-agent`. The
socket is mode `0600`, set with `chmod` after `bind` because a process-wide
`umask` would race other threads. Its directory must be mode `0700`: a missing
directory is created and later removed by `stop()`, and an existing one must
be ours and closed to group and others. A stale socket at the path is
replaced, while a non-socket file there fails the start. `stop()` closes every
connection and unlinks the socket. While no request is being answered, a
connection has `idleTimeout` (default 30 s) to deliver its next complete
request. Signing is never cut off, so a slow Keychain prompt still finishes.
Nothing logs request data. The server is unavailable on Windows.

`onSignature` (issue #358) tells the host which process asked for each
signature. `ssh-agent` has no counterpart: it reads only the peer's uid.

```swift
let agent = try await SSHAgentServer.start(socketPath: socketPath, identities: identities) { request in
    let client = request.peerPID.map { "pid \($0)" } ?? "unknown process"
    log("\(client), \(request.fingerprint): \(request.result)") // pid 4711, SHA256:…: signed
}
```

- The report is an `SSHAgentSignatureRequest`: the key's SHA-256 fingerprint,
  the client's process ID, and `signed` or `refused`. The data to be signed is
  not part of it, so a log can't leak it.
- The process ID is read when the connection is accepted, with `LOCAL_PEERPID`
  on Darwin and `SO_PEERCRED` on Linux and Android. It is nil when the platform
  can't tell, and the request is answered all the same.
- `refused` means the client got `SSH_AGENT_FAILURE`, because the key isn't
  listed or its identity failed to sign. That includes keys of a type the agent
  can't serve, such as RSA. A malformed request isn't reported. Neither is a
  client dropped for its uid, which never gets to ask.
- The observer runs before the reply goes out, so a slow one holds up its own
  client. It hears the outcome and can't change it.

Tests:

- A throwaway `sshd` accepts an in-memory P-256 identity through a GitKitSSH
  fetch, `SSHClient` and `ssh`, with `IdentitiesOnly` admitting and excluding
  keys as `pubkey_prepare` does.
- `ssh-add -L` lists the agent's key, `ssh -o IdentityAgent=…` logs in, and
  `ssh-keygen -Y sign` through the agent verifies with both OpenSSH and
  SSHKit.
- `ssh-keygen -Y verify -n git` accepts external-identity SSHSIG output.
- CryptoKit verifies agent signatures, raw and DER.
- `ssh-add -T` clients, each a process of its own, are reported with their own
  process ID, also with two requests in hand at once. A key that isn't listed
  and an identity that declines are reported as refused.
- A wrong uid (skipped as root), an oversized or an empty message, and an
  idle timeout all close the connection.
- The socket and directory have the right modes, and stale-socket and
  open-directory handling work.

## Module layout

```
Sources/SSHKit/Lib/
  SSHError.swift                       OpenSSH-worded errors (host key / auth / config)
  SSHPatternList.swift                 shared Host/known_hosts glob matcher
  SSHPath.swift                        tilde expansion via Shell.homeDirectory
  SSHPublicKeyDescribing.swift         algorithm id / sshkey_type() short name / SHA256 fingerprint
  Config/
    SSHConfig.swift                    ssh_config(5) parser + resolve(host:)
    SSHHostConfig.swift                resolved per-host settings
    SSHStrictHostKeyChecking.swift     yes / no / ask / accept-new
  KnownHosts/
    KnownHostsStore.swift              parse / load / match / record
    KnownHostsEntry.swift              one parsed line (plain or hashed)
    HostKeyHashing.swift               |1| HMAC-SHA1 hashed host field
  Identity/
    IdentityLoader.swift               loads an OPENSSH PRIVATE KEY file, prompting for an
                                        encrypted one's passphrase and retrying like ssh(1)
    OpenSSHPrivateKeyFile.swift        openssh-key-v1 container parser + decrypt
    SSHWireReader.swift                SSH binary wire format (uint32/string/mpint)
    SSHPassphrasePrompt.swift          /dev/tty passphrase prompt (ssh(1) wording, echo off)
    BCryptPBKDF.swift                  bcrypt_pbkdf() port (openssh-key-v1's "bcrypt" KDF)
    Blowfish.swift                     Blowfish primitive BCryptPBKDF's bcrypt_hash() needs
    SSHIdentityDecryptionError.swift   non-fatal "wrong/declined passphrase" (vs. SSHError)
  Client/
    SSHClient.swift                    connect + exec/shell, optional PTY
    SSHHostKeyVerifier.swift           NIOSSHClientServerAuthenticationDelegate
    SSHPublicKeyAuthenticationDelegate.swift   NIOSSHClientUserAuthenticationDelegate
    SSHExecChannel.swift               async stdin/stdout/stderr + exit status + window-change
    SSHExecChannelHandler.swift        bridges channel events incl. pty-req success/failure
    SSHLocalTerminal.swift             local termios/winsize → pty-req; raw-mode enter/leave
    SSHClientChannelError.swift        connection/channel-level errors (not OpenSSH-worded)

Tests/SSHKitTests/
  Fixtures/                 real ssh-keygen-generated keys, known_hosts, ssh_config
  Support/                  InProcessSSHServer (portable)

Tests/SSHTestSupport/      ThrowawaySSHD + helpers (macOS/Linux), the `SSHTestSupport` product

Sources/SSHKit/SSHCommand/  hand-rolled ssh argv parser + non-interactive driver
Sources/SSHKit/ssh/          standalone executable entry point
Tests/SSHTests/              argv and OpenSSH usage/exit-code tests
```

`SSHKit` (target name matches the umbrella folder, per AGENTS.md's naming
convention), `SSHCommand`/`ssh`, and `GitKitSSH` (see
[below](#gitkitssh-issue-113)) ship today.

`SSHCommand` implements `ssh host [command]` with
`-p`/`-l`/`-i`/`-o`/`-F`/`-t`/`-T`. An explicit `-F` file must open, while the
default `~/.ssh/config` remains optional like OpenSSH. A command-less
invocation opens the login shell (RFC 4254 §6.5 `shell`), exactly like real
`ssh host` with no trailing command. OpenSSH-style verbose diagnostics (`-v`)
are still not silently ignored: it takes the illegal-option/usage exit-255
path, same as any other genuinely unsupported flag.

## SDK API surface

```swift
import SSHKit

let config = try await SSHConfig.load(path: "~/.ssh/config")
let hostConfig = try config.resolve(host: "example.com")

let identities = try await IdentityLoader.loadAvailable(paths: hostConfig.identityFiles)
let knownHosts = try await KnownHostsStore.load(paths: hostConfig.userKnownHostsFile)

let client = try await SSHClient.connect(
    host: hostConfig.hostName,
    port: hostConfig.port,
    username: hostConfig.user ?? currentUsername,
    identities: identities,
    knownHosts: knownHosts,
    userKnownHostsFilePath: hostConfig.userKnownHostsFile.first,
    strictHostKeyChecking: hostConfig.strictHostKeyChecking
)

let exec = try await client.exec("git-upload-pack '/repo.git'")
for await chunk in exec.stdout { ... }
let status = try await exec.exitStatus
try await client.close()
```

`exec(_:pseudoTerminal:pseudoTerminalRequired:)` and
`shell(pseudoTerminal:pseudoTerminalRequired:)` both accept an optional
`SSHChannelRequestEvent.PseudoTerminalRequest` — `SSHLocalTerminal
.pseudoTerminalRequest()` builds one from the local controlling terminal
(fd 0: `TERM`, window size, termios mode flags). `pseudoTerminalRequired`
decides what a rejected `pty-req` does: `true` (an explicit `-t`/`-tt`) throws
`SSHClientChannelError.pseudoTerminalRequestFailed`; `false` (an automatic
request, e.g. a command-less login shell) falls back silently to a PTY-less
session on the same channel. `SSHExecChannel.hasPseudoTerminal` reports which
actually happened. `SSHExecChannel.sendWindowChange(columns:rows:...)` sends
a `window-change` request for `SIGWINCH`.

`SSHClient.connect` returns once the TCP connection is up **and**
host-key verification has resolved — a bad host key fails here,
immediately, the way real `ssh` aborts before user auth even starts.
Public-key authentication completes lazily: an exhausted-identities
failure surfaces the first time `exec(_:)` is called, as
`SSHError.permissionDenied`.

Connect cancellation closes the underlying channel, and channel teardown
settles both the host-key-completion and authentication-exhaustion
promises on every path. Dropping a connected `SSHClient` without an
explicit `close()` also initiates that teardown. This prevents NIO's
debug promise-leak trap when a connection attempt is abandoned midway.

#### Cancellation (issue #300)

`EventLoopFuture.get()` ignores task cancellation, so cancelling a task
alone never ends a wait on a stalled peer. Every NIO wait in `SSHClient`
and `SSHExecChannel` instead pairs the wait with resource teardown:
cancellation requests the connection's closure (`close(promise: nil)`,
never blocking an event loop), and the wait then ends with the future's
own outcome, surfaced as `CancellationError`. Nothing is abandoned.

- **Connect.** A cancelled task never creates an event-loop group. The
  bootstrap's channel initializer hands the socket to an
  `SSHConnectionAttempt` before TCP connect starts — every candidate
  socket, when a host name resolves to several addresses and NIO's Happy
  Eyeballs connector races them — so cancellation closes them all: an
  in-flight connect fails at once, a stalled handshake's
  host-key promise fails through the close callback, and a socket that
  connects after cancellation won is closed rather than returned. The
  event-loop group is shut down on that path as on every other one.
- **Session establishment.** Opening the session channel (which waits
  for user authentication), `pty-req`, and the `exec`/`shell` request
  close the connection when cancelled; NIOSSH then fails every pending
  channel creation.
- **Exec channel.** `write`, `closeStdin`, `sendWindowChange`,
  `exitStatus` and `waitUntilClosed` close the *whole connection* when
  cancelled. Closing only the session channel would wait for the peer's
  `SSH_MSG_CHANNEL_CLOSE`, so a stalled peer could still hold the wait;
  dropping the connection fails pending writes, the exit status, and
  finishes stdout/stderr.

GitKitSSH bridges every libgit2 transport call (connect, read, write,
and the EOF exit-status/stderr wait) through `BlockingBridge`, which
carries the native operation's cancellation (`BlockingBridgeCancellation`
from `GitRepositoryOperation`/`GitClient`). Cancelling that bridge calls
`SSHClient.abort()` (SPI). libgit2 then sees the read or write fail,
unwinds, and closes the channel. `close()` runs on libgit2's own thread,
outside the cancelled bridge, and is idempotent. A connection that
finishes opening after cancellation won is closed by the bridge's
`onDiscard`, never handed to libgit2. The libgit2 turn is released
once the native operation has unwound. `GitKitSSHCancellationTests`
checks this for a real `Repository.push` and a plain `GitClient.push`,
each stalled on read, write and connect, and in the handshake over a
real loopback socket. The cancelled push throws `CancellationError`, a
stalled session is aborted and closed (over loopback, the peer sees its
connection close), and an operation queued behind the push reads the
repository's branch. The tests don't measure how long that takes: a
watchdog ends any stall that cancellation leaves standing, and they
assert that it was never needed.

A cancelled push can leave the remote in an indeterminate state: the
peer may already have received, and applied, part of it. Nothing
retries automatically, and nothing falls back to an external `git` or
`ssh`.

**Deferred: `ConnectTimeout`, `ServerAliveInterval`,
`ServerAliveCountMax`.** `SSHConfig` recognizes these keywords but does
not implement them. A peer that stalls is detected only when the caller
cancels. There is no default idle deadline either: an arbitrary one
would differ from OpenSSH, which waits indefinitely when these options
are unset. Implementing OpenSSH's connect-timeout and keepalive
semantics is separate work.

### Scope (issue #112)

- `ssh_config(5)`: `Host`, `HostName`, `Port`, `User`, `IdentityFile`,
  `IdentitiesOnly`, `UserKnownHostsFile`, `StrictHostKeyChecking`. Every
  other real keyword is recognized (so real config files still parse)
  but has no effect; a genuinely unknown keyword is a bad-configuration
  error, matching `readconf.c`. `Match` blocks are recognized but never
  apply — this port doesn't evaluate `Match` conditionals.
- `known_hosts`: plain and hashed (`|1|`) entries, `*`/`?` glob +
  comma-list + `!`-negation host patterns. No `@cert-authority`/`@revoked`
  markers, no `CheckHostIP`, no `VerifyHostKeyDNS`.
- Keys: ed25519 and ECDSA (P-256/384/521) `openssh-key-v1` files, encrypted
  or not (see [Phase 3](#phase-3-interactive-sessions--encrypted-keys-issue-115)
  below). No RSA, no ssh-agent — see Phase 0 findings below for why.
- Auth: public key only (no password / keyboard-interactive / host-based).
- Channels: exec and shell (stdin/stdout/stderr + exit status), optionally
  with a PTY — see [Phase 3](#phase-3-interactive-sessions--encrypted-keys-issue-115)
  below. No port forwarding.
- `StrictHostKeyChecking ask`'s interactive confirmation is still
  unimplemented: `ask` behaves exactly like real `ssh` under
  `BatchMode=yes` or a non-tty stdin — it fails closed without printing a
  prompt, because `confirm()` itself returns "no" silently in that case
  (`sshconnect.c` line 610-611).

## Phase 3: interactive sessions + encrypted keys (issue #115)

### Interactive sessions

`-t`/`-T` (`SSHArguments.requestTTY`, an `.auto`/`.no`/`.yes`/`.force` enum)
drive `SSHExecutable.shouldAllocatePseudoTerminal(for:stderr:)`, a direct port
of `ssh.c`'s `tty_flag` derivation (lines ~1378-1398): allocate for `-t`/`-tt`,
default to allocating when no command was given (a login shell), force off
for `-T`, then veto unless stdin is a real terminal (`isatty(0)`) — *unless*
`-tt` (`.force`) said to allocate one regardless. Vetoing a would-have-been
PTY prints OpenSSH's exact line, `"Pseudo-terminal will not be allocated
because stdin is not a terminal.\r\n"` (`logit()`'s plain stderr format,
`log.c`).

A command-less `ssh host` opens `SSHClient.shell(pseudoTerminal:
pseudoTerminalRequired:)` (RFC 4254 §6.5 `shell`); `ssh host command` opens
`exec(_:pseudoTerminal:pseudoTerminalRequired:)`. When a PTY was decided,
`SSHLocalTerminal.pseudoTerminalRequest()` builds the `pty-req`: `TERM` from
the environment, window size via `ioctl(0, TIOCGWINSZ, …)`, and termios mode
flags via `tcgetattr(0, …)` encoded by `SSHLocalTerminal.terminalModes(from:)`
— a port of `ssh_tty_make_modes()` (`ttymodes.c`) covering the
cross-platform subset of `ttymodes.h`'s `TTYCHAR`/`TTYMODE` table (BSD-only
characters like `VDSUSP`/`VSTATUS` and flags like `IUCLC`/`XCASE`/`OLCUC`
that don't exist in Linux's `termios.h` are left out, the same way
`ttymodes.h`'s own `#ifdef`s drop them there). Verified end-to-end against a
real throwaway `sshd` (`SSHClientThrowawaySSHDTests
.execWithPseudoTerminalAgainstRealOpenSSHServer`): it accepts this encoding
and allocates a PTY from it.

`SSHClient.requestPseudoTerminal(_:required:on:handler:)` always sends
`pty-req` with `wantReply: true` (`client_session2_setup`'s
`channel_request_start(ssh, id, "pty-req", 1)`,`clientloop.c`) and waits for
the peer's `SSH_MSG_CHANNEL_SUCCESS`/`_FAILURE` — surfaced via
`SSHExecChannelHandler`'s `expectReply(_:)`, armed on the channel's
`EventLoop` right before the request goes out, and resolved from
`ChannelSuccessEvent`/`ChannelFailureEvent`. What a `CHANNEL_FAILURE` reply
does depends on `pseudoTerminalRequired`, mirroring `client_status_confirm`'s
`CONFIRM_TTY`-vs-`CONFIRM_CLOSE` split (`clientloop.c`): `true` (`-t`/`-tt`
explicitly asked) throws `SSHClientChannelError.pseudoTerminalRequestFailed`,
which `SSHExecutable` turns into OpenSSH's fatal `"PTY allocation request
failed on channel 0\r\n"` and exit 255; `false` (an automatic request) is
silent — the subsequent `shell`/`exec` request still goes out on the *same*
channel, without a PTY, exactly like `client_status_confirm`'s non-fatal path
(`leave_raw_mode(0)`, then carry on). `SSHExecChannel.hasPseudoTerminal`
reports which actually happened, since the caller can't otherwise tell.

Once a PTY is allocated, `SSHExecutable.relay` puts fd 0 into raw mode via
`SSHLocalTerminal.enterRawMode()`/`leaveRawMode(_:)` — a line-for-line port of
`enter_raw_mode()`/`leave_raw_mode()` (`sshtty.c`): `IGNPAR` set;
`ISTRIP`/`INLCR`/`IGNCR`/`ICRNL`/`IXON`/`IXANY`/`IXOFF` cleared on input;
`ISIG`/`ICANON`/`ECHO`/`ECHOE`/`ECHOK`/`ECHONL`/`IEXTEN` cleared on local
flags; `OPOST` cleared on output; `VMIN`=1/`VTIME`=0. Unlike `sshtty.c`'s
hidden `_saved_tio` static, the prior termios state round-trips through the
caller (there's no single global session here). A `SIGWINCH` handler
(`DispatchSource.makeSignalSource`, after `signal(SIGWINCH, SIG_IGN)` per the
standard GCD idiom) re-reads the window size and calls
`SSHExecChannel.sendWindowChange(columns:rows:pixelWidth:pixelHeight:)` —
the client side of `client_check_window_change()`'s `SIGWINCH` poll
(`clientloop.c`). None of this (raw mode, `SIGWINCH`) runs without an
allocated PTY, and none of it compiles on Windows (no termios/ioctl there;
`SSHExecutable` skips straight to the plain relay, which is moot anyway since
`SSHClient.connect` already traps on Windows — Phase 0 finding 7 below).

### Encrypted private keys

`OpenSSHPrivateKeyFile.parse(_:path:passphrase:)` now decrypts
`openssh-key-v1` containers whose `cipherName` isn't `"none"`, for
`kdfname "bcrypt"` with cipher `aes256-ctr` or `aes256-gcm@openssh.com` —
`ssh-keygen`'s own default for new-format keys and its AEAD alternative.
Every other cipher/KDF combination raises `SSHError.unsupportedKeyFormat`,
matching `cipher_by_name()` returning `NULL` (`SSH_ERR_KEY_UNKNOWN_CIPHER`,
`sshkey.c`).

`BCryptPBKDF.derive(passphrase:salt:rounds:keyLength:)` and `Blowfish.swift`
are from-scratch Swift ports of `openbsd-compat/bcrypt_pbkdf.c` and
`openbsd-compat/blowfish.c` — there is no bcrypt_pbkdf implementation
anywhere in this dependency graph (`swift-crypto` doesn't ship one), so this
port transcribes the reference algorithm directly: SHA-512 pre/post
processing (`Crypto.SHA512`) around an Eksblowfish-derived keystream
("bcrypt_hash", encrypting the 32-byte magic string
`"OxychromaticBlowfishSwatDynamite"` 64 times), PBKDF2-style iteration, and
the same non-linear output-interleaving `bcrypt_pbkdf.c` itself documents as
a deviation from plain PBKDF2. `Blowfish.piS`/`piP` (the S-box/P-box Pi-digit
tables `Blowfish_initstate` seeds with) are machine-extracted from
`blowfish.c`'s literal source — not hand-transcribed — and diffed
byte-for-byte against it (1042 constants, zero mismatches) before being
pasted into the Swift literal, specifically to rule out hex-transcription
bugs in a 1042-constant table.

Key material layout and cipher parameters match `private2_decrypt()`
(`sshkey.c`) and `cipher.c`'s `ciphers[]` table exactly: `bcrypt_pbkdf`
derives `keyLength + ivLength` bytes (first `keyLength` is the cipher key,
rest is the IV); `aes256-ctr` is `keyLength: 32, ivLength: 16, authLength: 0`
(`_CryptoExtras.AES._CTR`, whose 16-byte `Nonce` is exactly the initial
128-bit CTR counter block); `aes256-gcm@openssh.com` is `keyLength: 32,
ivLength: 12, authLength: 16` (`Crypto.AES.GCM`, no additional authenticated
data, matching `cipher_crypt(..., aadlen: 0, authlen)`). `aes256-ctr` has no
AEAD tag of its own — a wrong passphrase there is caught the same way
`PROTOCOL.key` §3 intends: the duplicated `checkint1`/`checkint2` fields in
the decrypted plaintext won't match. A GCM tag mismatch is caught directly by
`AES.GCM.open` throwing.

Both paths are verified against real `ssh-keygen -o`-encrypted fixtures
(`Tests/SSHKitTests/Fixtures/id_ed25519_enc_{ctr,gcm}_test`, passphrase
"correct horse battery staple") in `IdentityLoaderTests` — not just decrypted
successfully, but checked to produce the exact public key `ssh-keygen -y`
derives from the same files.

`IdentityLoader.load(path:passphrasePrompt:)` mirrors `load_identity_file`'s
retry loop (`sshconnect2.c`) exactly: an empty passphrase is always tried
first (covers both a genuinely unencrypted key and the edge case of an
empty-passphrase-encrypted one, and means `passphrasePrompt` is never called
at all for an unencrypted key), then up to 3 prompted retries
(`NumberOfPasswordPrompts`'s hardcoded default). An empty prompt response
("no passphrase given, try next key") or an exhausted retry budget
("bad passphrase given, try again...") both throw
`SSHIdentityDecryptionError` — deliberately *not* an `SSHError`, since
neither corresponds to one of OpenSSH's `fatal()` calls; `sshconnect2.c`'s
`load_identity_file` just returns `NULL` for both and moves on to the next
identity file. `IdentityLoader.loadAvailable(paths:passphrasePrompt:)`
catches exactly that and skips the identity, matching that non-fatal
behavior — only `load(path:)` called directly (an explicit, single
`IdentityFile`) lets it propagate.

`SSHPassphrasePrompt.readFromTTY` is the default `passphrasePrompt`: opens
`/dev/tty` (not stdin — this port's callers are commonly non-interactive, and
a redirected stdin shouldn't see prompt text or have its data mistaken for a
passphrase), disables `ECHO` via `tcgetattr`/`tcsetattr`, and prints
`sshconnect2.c`'s exact wording: `"Enter passphrase for key '%.100s': "`.
Matches `read_passphrase(prompt, 0)`'s behavior (the flags
`load_identity_file` passes) when no controlling terminal is available and no
`SSH_ASKPASS` is configured: a missing `/dev/tty` is treated as the user
declining, with no GUI askpass fallback (out of scope here).

### Deferred: ssh-agent / Secure Enclave signing

Explicitly out of scope for this PR, per the operator's existing plan on
#111/#115: mainline `apple/swift-nio-ssh` (confirmed again at the version
pinned in Phase 0 finding 1 below) has **no external-signer hook** —
`NIOSSHPrivateKey`'s backing store is a closed, internal enum, so an identity
can only ever be a concrete key type this port decrypts itself, never a
handle to ssh-agent (`SSH_AUTH_SOCK`) or the Secure Enclave. Adding one needs
either an upstream change to `swift-nio-ssh` (Citadel's fork shows the shape:
a `NIOSSHPrivateKeyProtocol` with `signature(for:)`) or a fork of
`swift-nio-ssh` itself — both bigger decisions than this port makes on its
own. **TODO for a future phase:** get the operator's sign-off on
fork-vs-upstream-PR before any ssh-agent/Secure Enclave work starts; nothing
gets filed upstream without that sign-off either.

## GitKitSSH (issue #113)

Flat library, `Sources/GitKitSSH/`, implementing GitKit 2.2.0's
`GitSSHTransportProvider`/`GitSSHChannel` hook
([`Sources/GitKit/SSHTransport.swift`](https://github.com/Cocoanetics/GitKit/blob/main/Sources/GitKit/SSHTransport.swift))
over `SSHKit`'s exec channel, so GitKit's `ssh://`/scp-style fetches and
pushes run in-process instead of shelling out to `/usr/bin/ssh` via
libgit2's `ssh_exec`.

```
Sources/GitKitSSH/
  GitKitSSH.swift                     install() / uninstall() — opt-in registration
  GitKitSSHTransportProvider.swift    GitSSHTransportProvider over SSHKit
  GitKitSSHChannel.swift              GitSSHChannel bridging SSHExecChannel's async streams
  (ForgeKit) BlockingBridge.swift      TaskExecutor + semaphore blocking bridge
  GitKitSSHStderrCollector.swift       drains one channel's stderr concurrently with stdout
  GitKitSSHRemoteCommandError.swift    carries a failed remote command's stderr/exit status

Tests/GitKitSSHTests/
  GitKitSSHEndToEndTests.swift         clone / fetch / push + auth / host-key / missing-repo failures
  GitKitSSHTransportProviderQuotingTests.swift   shellQuote unit tests (quote/bang/space/injection)
  Support/ThrowawaySSHD.swift          duplicated from Tests/SSHKitTests/Support (macOS/Linux)
```

### Host/port/user resolution

`GitKitSSHTransportProvider.openChannel(host:port:user:command:)` receives
whatever the git URL itself specified (`ssh://[user@]host[:port]/path` or
scp-style `user@host:path` — parsed by GitKit, not this port). It layers
`ssh_config(5)` under that the same way `ssh(1)` does: `SSHConfig.resolve(host:)`
supplies `HostName`/`Port`/`User`/`IdentityFile`/`UserKnownHostsFile`/
`StrictHostKeyChecking` for the host, and the URL's own `port`/`user` (when
present) win over the config's. The remote command sent over the exec
channel is `<command> '<path>'` — `git-upload-pack '/repo.git'`,
`git-receive-pack '/repo.git'`, or `git-upload-archive '/repo.git'` —
exactly as `GitSSHTransportProvider.openChannel`'s doc comment specifies.
`path` is shell-quoted by `GitKitSSHTransportProvider.shellQuote(_:)`,
matching git's own `sq_quote_buf` (`quote.c`): wrap in single quotes, turn
each embedded `'` into `'\''` and each `!` into `'\!'` (the latter defends
a remote login shell that is csh/tcsh, where `!` triggers history
expansion even inside single quotes) — a path straight from a parsed
remote URL is otherwise attacker-controlled input reaching a remote shell
command line.

### Threading bridge

GitKit's `GitSSHChannel` contract is synchronous and is called directly by
libgit2's C callbacks, on whichever thread is driving the git operation
(`Repository.fetch`/`clone`/`push` are themselves synchronous, throwing
calls — not `async`). `GitSSHChannel.read`/`write`/`close` must block that
thread until they can make progress; they must never `await` a Swift
concurrency task directly, since that would hop off the calling thread,
which libgit2 does not expect.

`BlockingBridge.runBlocking(_:)` is the bridge: on runtimes that support
SE-0417 (`Task(executorPreference:)`), it starts a task with a preference
for `BlockingBridgeExecutor`'s dedicated, non-cooperative-pool OS thread,
then blocks the *calling* thread on a `DispatchSemaphore` until that task's
async work — an `SSHExecChannel` read/write, or `SSHClient.connect`/`exec`
during `openChannel` — finishes. The task-executor preference matters
beyond initial scheduling: it follows the task through SSHKit's
nonisolated async APIs, which otherwise move to the global cooperative
executor under SE-0338.

Earlier builds started a plain unstructured `Task` here instead, which
Swift schedules onto its cooperative thread pool. `SwiftGit`'s
`GitClient` drives libgit2 from `async` code
(`Libgit2Sandboxing.runIsolated`), so the thread calling into
`runBlocking` can itself already be a cooperative-pool thread — blocking
it on a semaphore while the spawned `Task` waited for a pool thread of
its own to free up deadlocked outright once the pool was exhausted (a
single-core CI/agent sandbox, or several concurrent `GitKitSSH`
operations in one process, per issue #113's stated MissionControl
adoption plan).

The close path uses NIO futures synchronously, never on an EventLoop
thread. Event-loop-group shutdown delivers its callback on a private
`SSHClient` dispatch queue rather than the global queue, so teardown also
completes while every cooperative-pool worker is occupied. The
`cloneCompletesUnderSaturatedCooperativePool` end-to-end test saturates
that real pool while a separate OS thread performs a full SSH clone,
including disconnect and event-loop shutdown.

`TaskExecutor` is unavailable before macOS 15 / iOS 18 / tvOS 18 /
watchOS 11. On those older Apple runtimes, `runBlocking` falls back to
the dedicated-thread global actor used by the original implementation.
That keeps actor-isolated bridge scheduling off the pool, but SE-0338
nonisolated SSHKit calls can still require a cooperative-pool worker;
the full pool-starvation guarantee therefore applies only where SE-0417
is available (and on non-Apple runtimes where the API is unconditionally
available).

The dedicated thread names itself (`Thread.current.name = ...`) only
after dequeuing its first job, not at the top of its entry closure and
not via `thread.name = ...` before `start()`. On Linux,
swift-corelibs-foundation's `Thread.name` setter is a no-op while
`_thread` is still nil, and `Thread.start()` assigns that handle only
*after* `_CFThreadCreate` returns — so the entry can run (and even
reach its first `Thread.current.name = ...`) before the assignment
lands. The first enqueue happens after `init`/`start()` returns, and
the queue's condition synchronizes that write, so naming after the
first dequeue always sees a live `_thread`. Without that, Linux keeps
reporting the inherited process name (`SwiftPortsPacka…`), which is
what flaked `runBlockingUsesDedicatedThread` on `build-linux` in #139 —
not a lost SE-0417 executor preference. Darwin doesn't hit the same
gap; the suite still asserts both the diagnostic name and stable
`Thread` identity across `runBlocking` calls and a real async
suspension.

`GitKitSSHChannel` buffers leftover bytes between `read(into:)` calls
(`SSHExecChannel.stdout` delivers arbitrarily-sized chunks that rarely
line up with libgit2's requested buffer size) and is `@unchecked
Sendable`: libgit2 guarantees serialized, single-threaded access to one
channel for its whole lifetime (ls-refs probe through the final
upload-pack/receive-pack exchange, per GitKit's
`SSHSubtransportContext`), so the unsynchronized mutable iterator/buffer
state is safe in practice despite not being statically checked.

### Registration is opt-in

`GitKitSSH.install(sshConfigPath:)` / `GitKitSSH.uninstall()` wrap
GitKit's `GitSSHTransport.register(_:)`/`unregister()` directly — same
one-at-a-time, process-global synchronization contract. Neither
`SwiftGit` nor `GitCommand` calls `install()`: only SwiftPorts' `git`
executable (`Sources/SwiftGit/git/Entry.swift`) does, at startup, before
any command runs. A host that doesn't link `GitKitSSH` (or that never
calls `install()`) keeps libgit2's `ssh_exec` fallback unchanged — which
is also why `GitKitSSH` had to stay out of `SwiftGit`'s own target
dependencies.

Within the `git` executable itself, calling `install()` is further gated
behind an env var, **default off**:
`SWIFTPORTS_GIT_INPROCESS_SSH=1`. `GitKitSSH` only loads unencrypted
ed25519/ECDSA identities (no ssh-agent, no RSA, no encrypted keys — see
the Phase 0 findings below) and has no interactive prompt for
`StrictHostKeyChecking ask`'s first-connect confirmation (no TTY
plumbing — see the Scope section above). Registering it unconditionally
would silently break interactive clones/fetches/pushes that rely on any
of those (an exhausted-identities failure instead of a working
ssh-agent/RSA key, or a hard failure instead of OpenSSH's "are you sure
you want to continue connecting" prompt for a brand-new host). So
interactive use of this `git` executable keeps libgit2's `ssh_exec`
fallback — and everything that comes with shelling out to the system
`ssh(1)` — until Phase 3 (#115) adds agent/RSA/encrypted-key support and
an interactive prompt to `GitKitSSH` itself. A non-interactive host that
already fully controls its own `known_hosts` and identities
(MissionControl, CI) sets the env var, or — equivalently, and the only
option for a host that embeds `GitKitSSH` as a library rather than
spawning this `git` executable — calls `GitKitSSH.install()` itself.

### Error wording

`openChannel`/`read`/`write` propagate `SSHError` values unwrapped.
GitKit's subtransport bridge catches them and calls `String(describing:
error)`, which resolves to `SSHError.description` for every case here —
so a host-key mismatch or an exhausted-identities failure surfaces to a
GitKit caller as a `Libgit2Error` whose message is OpenSSH's own wording
("Host key verification failed.", "`user@host`: Permission denied
(publickey)."), not a GitKitSSH-specific message.
`GitKitSSHEndToEndTests` asserts both verbatim against a real throwaway
`sshd`.

`GitKitSSHChannel` also surfaces failures from the remote command itself
(`git-upload-pack`/`git-receive-pack` exiting non-zero — e.g. the
repository path doesn't exist on the remote), not just transport-level
failures. `GitKitSSHStderrCollector` drains the exec channel's stderr
into a buffer concurrently with `read(into:)` consuming stdout (a
background `Task` over `SSHExecChannel.stderr`, guarded by a lock since
it runs alongside the synchronous `read`/`write` calls). When `stdout`
hits true EOF, `GitKitSSHChannel` checks `SSHExecChannel.exitStatus`
(already resolved by then — the exit-status event always arrives before
`SSHExecChannelHandler.channelInactive` finishes both streams); a
non-zero status throws `GitKitSSHRemoteCommandError`, carrying whatever
stderr text was collected (or just the exit status, if the remote wrote
none). Without this, libgit2 would only ever see a generic EOF/protocol
failure instead of the remote's own diagnostic.

## Phase 0 findings (verified against source at the pinned commits)

`apple/swift-nio-ssh` at `149f32f` (2026-10-07, tag `0.15.0`,
2026-07-28) and `openssh-portable` at `73c1399` (2026-10-11).

1. **Key types.** `NIOSSHPrivateKey`'s backing store is an internal,
   closed enum: `ed25519`, `ecdsaP256`, `ecdsaP384`, `ecdsaP521`, and
   (Darwin-only) `secureEnclaveP256`
   (`Sources/NIOSSH/Keys And Signatures/NIOSSHPrivateKey.swift`).
   **No RSA, and no pluggable/external signer** — signing happens
   internally against concrete `Crypto` key types. This rules out RSA
   and ssh-agent/Secure-Enclave delegation for Phase 1, matching the
   operator's decision.
2. **Cipher suite.** `Constants.bundledTransportProtectionSchemes` is
   `[AES256GCMOpenSSHTransportProtection, AES128GCMOpenSSHTransportProtection]`
   (`Sources/NIOSSH/Constants.swift`) — `aes256-gcm@openssh.com` /
   `aes128-gcm@openssh.com`, matching the issue's Phase 0 note.
3. **Client API shape.** `SSHClientConfiguration(userAuthDelegate:
   serverAuthDelegate:)`, `NIOSSHHandler(role: .client(...), allocator:,
   inboundChildChannelInitializer:)`, and
   `sshHandler.createChannel(_:channelType:_:)` for an exec channel —
   confirmed against `Sources/NIOSSHClient/main.swift` and
   `ExecHandler.swift`. Channel I/O is `SSHChannelData` (`.channel` /
   `.stdErr` cases); the exit status arrives as a
   `SSHChannelRequestEvent.ExitStatus` user-inbound event. `SSHKit`
   wraps this in its own `ChannelInboundHandler`
   (`SSHExecChannelHandler`) that yields to `AsyncStream`s instead of
   real file descriptors, since the demo code writes straight to stdout.
4. **`NIOSSHPublicKey(openSSHPublicKey:)`** parses the standard
   `"algorithm-id base64-key"` line used by both `known_hosts`' third
   field and `ssh-keygen`'s `.pub` output
   (`Sources/NIOSSH/Keys And Signatures/NIOSSHPublicKey.swift`) — reused
   directly for `KnownHostsEntry` parsing instead of re-implementing the
   public-key wire format.
5. **Auth exhaustion is a no-op in `swift-nio-ssh` 0.15.0.** When a
   `NIOSSHClientUserAuthenticationDelegate` reports it has no further
   offer (succeeds `nextChallengePromise` with `nil`), nothing closes or
   fails the connection:
   `NIOSSHHandler.processInboundMessageResult`'s `.possibleFutureMessage`
   case is a literal `case .success(.none): // Do nothing` (no caller of
   `UserAuthenticationStateMachine.noFurtherMethods()` exists in the
   package at all — it's unreachable dead code). Left alone, this hangs
   the connection forever instead of failing like
   `sshconnect2.c`'s `fatal("... Permission denied ...")`.
   `SSHPublicKeyAuthenticationDelegate.exhaustedPromise` and
   `SSHClient.exec(_:)`'s use of it are this port's workaround: close the
   connection and fail the pending channel-open promise ourselves the
   moment exhaustion is detected, rather than depend on upstream to do
   it. Worth reporting upstream separately from this port.
6. **Private-key container.** `openssh-key-v1`'s layout
   (`PROTOCOL.key` in `openssh-portable`) and the per-key-type private
   blob layout (`ssh_ed25519_serialize_private()` in `ssh-ed25519.c`
   lines 67-78: `string pub(32) + string sk(64, seed‖pub)`;
   `ssh_ecdsa_serialize_private()` in `ssh-ecdsa.c` lines 145-159:
   `string curve-name + string Q + mpint d`) are read with a small,
   local `SSHWireReader` — `NIOSSH`'s own wire-format helpers
   (`readSSHString`/`writeSSHHostKey`) are `internal` to that module and
   not visible here.
7. **`swift-nio-ssh` 0.15.0 cannot run its protocol handshake on
   Windows at all.** `CSPRNG` (`Sources/NIOSSH/CSPRNG.swift`), which
   NIOSSH uses internally for protocol-level randomness (KEX ephemeral
   keys, packet padding), is gated
   `#if canImport(Darwin) || os(Linux) || os(Android)` and
   `fatalError("Platform does not have a supported CSPRNG")` on every
   other platform — confirmed by `build-windows` CI crashing with that
   exact message the instant a real connection attempted KEX. This is
   independent of this port's own code: `SSHKit` compiles cleanly on
   Windows, but any `SSHClient.connect(...)` there will trap. Apple
   platforms (via `canImport(Darwin)`, covering iOS/tvOS/watchOS too)
   and Android are both fine. Tracked as a pure upstream gap — worth
   reporting to `apple/swift-nio-ssh` separately from this port; nothing
   in `SSHKit` can work around a `fatalError` inside a dependency.

## OpenSSH message/exit-code fidelity (quoted, with citations)

Every message `SSHError` carries, and the fact that each of these is
always exit 255 (OpenSSH's `fatal()`), is quoted from
`openssh-portable` at `73c1399`:

- **Host key verification failed** — the single, constant final line
  for every host-key failure (new host under strict checking, a
  changed key, or a declined/impossible interactive confirmation):
  `fatal("Host key verification failed.")`, `sshconnect2.c` line 104.
- **New host, `StrictHostKeyChecking yes`** —
  `error("No %s host key is known for %.200s and you have requested
  strict checking.", type, host)`, `sshconnect.c` lines 1204-1206.
- **New host, `ask`, non-interactive** — no extra line at all:
  `confirm()` checks `options.batch_mode` *before* printing anything
  and returns 0 (`sshconnect.c` lines 610-611), so the only output is
  the constant final line above. `SSHKit` has no TTY, so this is the
  only path it can take for `ask`.
- **Changed host key** — the full `@@@...@@@`/"WARNING: REMOTE HOST
  IDENTIFICATION HAS CHANGED!" banner plus the trailing "Offending …
  key in `<file>:<line>`" note (`warn_changed_key()`, `sshconnect.c`
  lines 1715-1736, and `check_host_key()` lines 1342-1350) — for every
  policy except `StrictHostKeyChecking no`, which lets it through
  unconditionally (`sshconnect.c` line 1356).
- **Auth exhausted** —
  `fatal("%s@%s: Permission denied (%s).", user, host, authlist)`,
  `sshconnect2.c` line 543.
- **`known_hosts` hashed field** — `HASH_MAGIC "|1|"` + base64 salt +
  `HASH_DELIM '|'` + base64 `HMAC-SHA1(key: salt, message: hostname)`,
  salt length = `ssh_hmac_bytes(SSH_DIGEST_SHA1)` = 20 bytes
  (`hostfile.c` lines 59-60, 115-150).
- **`ssh_config` first-value-wins** — single-value keywords only take
  the first value seen across every matching `Host` block:
  `if (*activep && *intptr == -1) *intptr = value` (the `parse_time`/
  `parse_int` pattern, `readconf.c` lines 1237-1238, 1596-1597) and
  `if (*activep && *charptr == NULL) *charptr = xstrdup(arg)` for
  string options (`readconf.c` lines 1458-1459). `IdentityFile` is the
  documented exception — it accumulates across every matching block,
  unconditionally (`readconf.c` lines 1404-1422).
- **`ssh_config` default `IdentityFile` order** — real `ssh` tries
  `id_rsa`, `id_ecdsa`, `id_ecdsa_sk`, `id_ed25519`, `id_ed25519_sk`,
  then (2026-era OpenSSH) `id_mldsa44_ed25519`, in that order
  (`readconf.c` lines 2930-2941). `SSHHostConfig.defaultIdentityFiles`
  narrows this to the two types this port implements, in the same
  relative order: `id_ecdsa`, `id_ed25519`.
- **Unknown `ssh_config` keyword** —
  `fatal("%s: terminating, %d bad configuration options", filename,
  bad_options)` after the whole file is scanned (`readconf.c` lines
  2679-2681); a *recognized* keyword this port doesn't implement
  (`ForwardAgent`, `ProxyCommand`, …) is not an error
  (`readconf.c`'s own keyword table, lines 140-324).

## Android / Windows build check

Settled by this PR's own CI, across several rounds:

- **Android**: `SSHKit` (the library) is **not** added to
  `androidDroppedTargets`: it carries no `ArgumentParser` dependency
  (the only Android-specific constraint documented in
  [Android.md](Android.md)), and its other dependencies —
  `swift-nio`/`NIOCore`/`NIOPosix`, `swift-nio-ssh`, and
  `swift-crypto`'s `Crypto` — are each independently exercised on
  Android elsewhere in this graph already (`Crypto` via the `GitHub`
  target, which Android builds and tests). `SSHKitTests` **is** added
  to `androidDroppedTargets`: it links that same `Crypto` product's
  BoringSSL C++ target into its xctest bundle, which pollutes the
  Android cross-link exactly the way `GitHubTests` does (§2 in
  [Android.md](Android.md)) — the same reason `GitHubTests` is dropped
  while `GitHub` itself ships there. `build-android` is green with this
  split.
- **Windows**: `SSHKit` compiles and links cleanly — no target gating
  needed for the library. But `SSHClientTests` (in `SSHKitTests`), the
  suite that actually drives a live `NIOSSH` handshake, crashes there:
  see Phase 0 finding 7 above (`CSPRNG.swift` traps on every non-Darwin/
  Linux/Android platform). That test file is wrapped in `#if
  !os(Windows)` — `SSHKitTests`' pure-parsing suites
  (`SSHConfigTests`, `KnownHostsStoreTests`, `IdentityLoaderTests`,
  `SSHPatternListTests`, `SSHKnownHostsNameTests`) still run there, and
  `SSHClientThrowawaySSHDTests` was already macOS/Linux-only. This is a
  real functional gap, not a CI formality: `SSHClient.connect(...)`
  will trap on Windows at runtime until `apple/swift-nio-ssh` adds a
  Windows CSPRNG — tracked for the operator, not something a follow-up
  in this repo can fix.
- **`_CryptoExtras` (issue #115)**: added to `SSHKit`'s dependencies for
  `AES._CTR` (`aes256-ctr` key decryption). It's a sibling product in the
  same `swift-crypto` package as `Crypto`, built on the same
  `CCryptoBoringSSL` C target already exercised on Android via `Crypto`
  itself — expected to follow the same split as above (library ships,
  `SSHKitTests` stays dropped), but this PR hasn't independently watched
  an Android CI run confirm it; verify on the first Android failure if
  one shows up.

## Test strategy

- **Unit** (every platform): `SSHConfig` parsing (`Host` patterns,
  first-value-wins, bad-option detection), `KnownHostsStore` (plain +
  hashed matching, recording), `IdentityLoader` (round-trips a real
  `ssh-keygen`-generated private key against its own `.pub` file for
  ed25519 and all three ECDSA curves — plus, for issue #115, the same
  round-trip for `aes256-ctr`/`aes256-gcm@openssh.com`-encrypted fixtures,
  the retry/decline/skip semantics of its passphrase loop, and `-t`/`-T`/
  `-tt` parsing into `SSHArguments.requestTTY` in `SSHArgumentsParserTests`).
- **Protocol-level** (every platform except Windows — see the Android /
  Windows section above): `NIOSSH`'s own server role, bootstrapped
  in-process (`Support/InProcessSSHServer.swift`) — exercises KEX,
  host-key verification (OK / new / changed, under every
  `StrictHostKeyChecking` policy), public-key auth (including
  exhaustion → `permissionDenied`), a full exec round-trip, and (issue
  #115) `shell()`, an accepted `pty-req` + `exec`, and both outcomes of a
  rejected `pty-req` (fatal when required, silent same-channel fallback
  when not) via `FixedResponseExecHandler.acceptsPseudoTerminal`, without
  a real OpenSSH daemon.
- **Integration** (macOS/Linux only): a throwaway, unprivileged
  `sshd(8)` on an ephemeral port with a disposable host key and a
  single `authorized_keys` entry (`Support/ThrowawaySSHD.swift`) — the
  strongest available proof of wire compatibility with real OpenSSH,
  including (issue #115) that real `sshd` accepts this port's `pty-req`
  wire encoding (term, window size, termios modes) and allocates a PTY
  from it.
  Skips (doesn't fail) if no system `sshd`/`ssh-keygen` is present.
- **GitKitSSH, end-to-end** (macOS/Linux only, `GitKitSSHTests`): the
  same throwaway-`sshd` oracle, but driving real `Repository.clone`/
  `fetch`/`push` calls through `GitKitSSHTransportProvider` registered as
  GitKit's actual SSH transport — proving bytes flow correctly in both
  directions over the blocking bridge, not just that `SSHKit`'s own exec
  channel works. Also covers an unauthorized identity and a mismatched
  `known_hosts` entry, asserting the `Libgit2Error` each produces carries
  OpenSSH's exact wording.
