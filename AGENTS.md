# Agent instructions — SwiftPorts

A monorepo of pure-Swift, cross-platform reimplementations of standard
CLI tools and SDK clients. They share one `Package.swift`, one git
history, and one test runner.

## Today's targets

| Library        | Binary | What it ports                                     |
|----------------|--------|---------------------------------------------------|
| `ForgeKit`     | —      | Host-agnostic CLI plumbing: ANSI/TTY, Git client (Process + No-op), Secret store (Keychain + InMemory). Used by `GitHub` and the upcoming `GitLab`. |
| `ZipKit`       | —      | PKZIP archive operations on libarchive via `marcprux/swift-archive`. Shared by Zip / Unzip / GitHub. |
| `ZipCommand`   | `zip`  | Info-ZIP `zip(1)` — create archives. |
| `UnzipCommand` | `unzip`| Info-ZIP `unzip(1)` — extract / list / test / pipe. |
| `GitHub`       | —      | GitHub SDK: API client, Codable models, OAuth device flow, GraphQL. No ArgumentParser dependency. |
| `GhCommand`    | `gh`   | The `gh` subcommand tree — built on top of `GitHub` + `ForgeKit`. SwiftBash extends `GhCommand` to register the whole tree as a Bash builtin. |
| `SigstoreKit`  | —      | Sigstore verification for `gh attestation` (issue #341): port of the sigstore-go v1.4.0 verifier subset gh uses — protobuf-JSON bundles (v0.1–v0.3) and trusted roots, DSSE signatures, Fulcio chains (swift-certificates), embedded SCTs, Rekor v1 signed entry timestamps / inclusion proofs / checkpoints, RFC 3161 timestamps, certificate identity policy — and a TUF client (go-tuf updater semantics) refreshing `trusted_root.json` from the upstream-embedded TUF roots. Only those `root.json` anchors are bundled: as upstream, a failed TUF refresh leaves that verifier out instead of falling back to a stored trusted root (offline verification takes `--custom-trusted-root`). No ArgumentParser; `SigstoreKitTests` is dropped on Android (BoringSSL). `GhCommand` builds `gh attestation verify / download / trusted-root` on it. |
| `GitLab`       | —      | GitLab SDK: REST API client (`X-Next-Page` pagination, Bearer auth, `gitlab.com` and self-hosted instances), Codable models, `RepositoryReference` with nested-subgroup support. No ArgumentParser dependency. |
| `GlabCommand`  | `glab` | The `glab` subcommand tree — built on top of `GitLab` + `ForgeKit`. Today: `issue list / view / create / close / reopen / note / subscribe / unsubscribe / delete / board`, `mr list / view / create / update / close / reopen / merge / approve / unapprove / note / subscribe / unsubscribe / checkout / diff / delete`, `ci list / view / trace / status / retry / cancel / trigger / run / lint`, `repo {view,list,create,clone,fork,archive,unarchive,edit,delete}`, `release {list,view,create,delete,download}`, `tag {list,create,delete}`, `variable {list,set,unset}`, `label {list,create,delete}`, `api`, `auth {status,login,logout,token}`. Uses libgit2 via `SwiftGit.GitClient` (no shell-out). |
| `GlamKit`      | —      | Markdown → ANSI renderer compatible with `charmbracelet/glamour`'s stylesheet model. Built on `swift-markdown` (CommonMark + GFM). Honors `GLAMOUR_STYLE`, terminal capability (`TERM` / `COLORTERM` / `NO_COLOR`), and emits OSC 8 hyperlinks when supported. `gh` / `glab` use it to render PR / issue / release bodies. |
| `GlamCommand`  | `glam` | `glamour(1)`-style CLI for piped Markdown — `glam README.md` or `cat README.md \| glam`. Honors `--style`, `--width`, and the same env-var resolution as the library. |
| `SwiftGit`     | —      | In-process `GitClient` impl backed by libgit2 1.9.x (vendored from `ibrahimcetin/libgit2` SwiftPM package). Drop-in replacement for `ForgeKit`'s `ProcessGitClient` — no system `git` binary required. HTTPS auth via `CredentialProvider` callback. Named `SwiftGit` (not `Git`) so its build artifacts don't case-fold-collide with the lowercase `git` exec on macOS. |
| `RipgrepKit`   | `rg`   | Pure-Swift port of `BurntSushi/ripgrep`. The `RipgrepKit` SDK ships a recursive `Walker` that honors `.gitignore` / `.ignore` / `.rgignore`, a `TypeRegistry` mirroring upstream's default type table, an `NSRegularExpression`-backed `PatternMatcher` (with literal / smart-case / word / line / multi-line modes), a `Searcher` that produces a `FileSearchResult` per file (with context lines, max-count, binary detection, CRLF and null-data line modes), and three printers — `StandardPrinter` (colored, headings, vimgrep, replace, only-matching), `SummaryPrinter` (`--count`, `--count-matches`, `-l`, `--files-without-match`), and `JSONPrinter` (rg `--json` schema compatible with editor / agent plugins). The `rg` CLI parses argv hand-rolled (flags can appear anywhere), honors `--type{,-not,-add,-clear,-list}`, `-g/--glob`/`--iglob`, `-A/-B/-C`, `--hidden`, `--no-ignore[-vcs,-dot,-exclude]`, `--ignore-file`, `--max-depth`, `--max-filesize`, `--encoding`, `--passthru`, `--vimgrep`, `--pretty`, `-e/-f` for multiple patterns, `--files`, `--stats`, and the full color spec (`--color`/`--colors`/`--no-color`). Exit codes mirror real rg (0 = match, 1 = no match, 2 = error). |
| `FdKit`        | `fd`   | Pure-Swift port of `sharkdp/fd`. Reuses `RipgrepKit`'s `Walker` / `IgnoreSet` / `GitignoreGlob` so ignore-rule semantics stay identical across the two tools — `WalkerOptions.dotIgnoreFilenames` swaps `.rgignore` for `.fdignore`. The `FdKit` SDK adds a tri-syntax `PatternMatcher` (regex / glob / fixed-string, basename- or full-path-matched), an `EntryFilter` covering fd's `--type` (file / directory / symlink / executable / empty / socket / pipe / block / char), `--size`, `--changed-within` / `--changed-before`, `-E/--exclude`, `--min-depth`, and `--max-results` knobs, plus a `Printer` that honors `--color`, `--print0`, `--absolute-path`, `--strip-cwd-prefix`, `--path-separator`, and the directory-slash decoration. The `fd` CLI hand-parses argv with the same "flags anywhere" shape as `rg`; covers `--glob`/`--regex`/`-F`, `-i/-s/--smart-case`, `-p/--full-path`, `-e/--extension`, `-t/--type`, `-E/--exclude`, `-S/--size`, `--changed-within`/`--changed-before`, `-d/--max-depth`/`--min-depth`/`--exact-depth`, `--max-results`/`-1`, `-H/--hidden`, `-I/--no-ignore`, `--no-ignore-vcs`/`--no-ignore-parent`/`--no-global-ignore-file`/`--no-require-git`, `-u`/`--unrestricted`, `--ignore-file`, `-a/--absolute-path`/`--relative-path`/`--strip-cwd-prefix`, `--path-separator`, `-0/--print0`, `--color`/`--no-color`, `-L/--follow`, `--one-file-system`, `-q/--quiet`. Exit codes mirror real fd (0 = match, 1 = no match, 2 = error). |
| `GitCommand`   | `git`  | The `git` subcommand tree — `init {--bare,-b <branch>} / clone / fetch / pull {--rebase, --[no-]verify-signatures} / checkout {-b/-B/--/<ref> --} / switch {-c/-C} / restore {--staged, --source} / push / add / reset {--soft,--mixed,--hard,-- <paths>} / status {-s,--porcelain,-b, ahead/behind} / commit {-S[<keyid>],--no-gpg-sign} / merge {--ff,--no-ff,--ff-only,-S,--[no-]verify-signatures} / rebase {<upstream>,--continue,--skip,--abort,--onto,-S} / cherry-pick {<commit>,--continue,--skip,--abort,-S} / diff / log {--oneline,--format (incl. %G?…),--stat,-p,-<n>,--show-signature,<a>..<b>,-- <paths>} / show {--show-signature} / blame / apply {--cached, --index} / reflog / describe {--tags,--dirty,--abbrev <n>} / ls-tree {-r, --name-only} / cat-file {-t,-s,-e,-p} / rev-parse {--short,--abbrev-ref,--git-dir,--show-toplevel,--is-inside-work-tree} / ls-files / mv / rm {--cached} / clean {-f, -n} / config {--get,--set,--list,--unset,--global,--system,--local} / stash {push,list,apply,pop,drop,clear,show,branch} / tag {-a -m, -s, -u, --no-sign, -d, -l, -n, -f, -v} / verify-tag {-v,--raw} / verify-commit {-v,--raw} / remote {-v, add, get-url, set-url, remove, rename} / branch {-d, -D, -m, -M, --show-current} / worktree {add,list,remove} / version`, with top-level `-C` / `-c` (and `GIT_CONFIG_*`), whose `include.path` / `includeIf.{gitdir,gitdir/i,onbranch,hasconfig}` entries read their files in place. Output and exit-code semantics mirror real git for every supported case. SwiftBash can register `GitCommand` as the `git` builtin to shadow system git. See [Docs/SwiftGit.md](Docs/SwiftGit.md) for the full module surface. |
| `SQLiteKit`    | `sqlite3` | `sqlite3` shell port over the **vendored** SQLite amalgamation (`stephencelis/CSQLite`, pinned `3.50.4` — engine consumed as a package, no blob in-repo). The `SQLiteKit` SDK is a thin `SQLiteDatabase` wrapper (open / `evaluate` / `execute` / `tableNames` / `schemaSQL` / introspection) plus a `ResultFormatter` rendering result sets in `list` / `csv` / `line` / `column` / `json` / `tabs` / `ascii` / `html` / `markdown` / `table` / `box` / `quote` / `insert` modes (the column-family modes honor `.width` with sqlite3's 60-column wrap, continuation rows, and right-justify; reals render full-precision `%!.20g` in round-trip modes via the `CSQLiteShim` C wrapper). The `sqlite3` CLI runs SQL from a trailing argument, stdin, or an interactive REPL with `sqlite> ` / `   ...> ` prompts (`-csv` emits LF vs `.mode csv` CRLF; flags `-header` / `-separator` / `-nullvalue` / `-readonly` / `-init` / `-cmd` / `-interactive` / `-safe`), and dispatches dot-commands `.tables .schema .fullschema .databases .indexes .mode .headers .separator .nullvalue .width .limit .read .open .dump .import .output .once .backup .restore .show .help .quit`. Database / `.read` / `.open` / `-init` paths go through ShellKit's `resolve` + `authorize` sandbox gate; `-safe` additionally refuses filesystem/shell dot-commands. Exit codes mirror real sqlite3 (0 ok, 1 error). See issue #43. |
| `SSHKit`       | `ssh`  | In-process, OpenSSH-compatible SSH client engine and `ssh(1)` command on mainline `apple/swift-nio-ssh`, including interactive sessions (PTY allocation, shell channel, window-change on `SIGWINCH`, local raw-terminal mode). `SSHCommand` hand-parses `-p -l -i -o -F -t -T destination command`; verbose-diagnostic (`-v`) is still deferred and fails as unsupported rather than being silently ignored. It is registered in `SwiftPortsCommands`. `SSHConfig` parses the `Host` / `HostName` / `Port` / `User` / `IdentityFile` / `IdentitiesOnly` / `UserKnownHostsFile` / `StrictHostKeyChecking` subset of `ssh_config(5)` with OpenSSH's first-value-wins semantics. `KnownHostsStore` parses plain and hashed (`|1|` HMAC-SHA1) `known_hosts` entries. `IdentityLoader` reads ed25519 and ECDSA `OPENSSH PRIVATE KEY` files, encrypted or not (`bcrypt_pbkdf` KDF, `aes256-ctr`/`aes256-gcm@openssh.com` ciphers, TTY passphrase prompt with retry) — no RSA, no ssh-agent/Secure Enclave signing (not supported by mainline swift-nio-ssh, or out of this port's current scope; see Docs/SSH.md). `SSHClient` connects, verifies the host key (failing closed, with OpenSSH's exact wording and `StrictHostKeyChecking` semantics, when non-interactive), authenticates with public keys in `IdentityFile` order, and exposes an exec/shell channel's stdin/stdout/stderr and exit status as async streams. See [Docs/SSH.md](Docs/SSH.md). |
| `GitKitSSH`    | —      | In-process SSH transport for GitKit (issue #113), implementing GitKit 2.2.0's `GitSSHTransportProvider`/`GitSSHChannel` hook over `SSHKit`'s exec channel for `git-upload-pack` / `git-receive-pack` / `git-upload-archive`. Resolves `host`/`port`/`user` through `ssh_config(5)` the way `ssh(1)` would. Bridges SSHKit's async stdin/stdout to the synchronous, libgit2-driven `GitSSHChannel` contract via an unstructured `Task` + semaphore, never by `await`ing from libgit2's own calling thread. Opt-in: `GitKitSSH.install()`/`.uninstall()`, called only by hosts that want it (SwiftPorts' `git` executable today) — never by `SwiftGit`/`GitCommand`, so `ssh://` clones fall back to libgit2's `ssh_exec` wherever it isn't linked. See [Docs/SSH.md](Docs/SSH.md). |
| `GitLFSKit`    | `git lfs` (via `GitCommand`) | Git LFS SDK (upstream 3.7.1, issue #184): `Pointer` v1 decode/encode, shared `LocalStore`, pointer inspection/comparison, filter configuration and standard hooks, and `.gitattributes` track/untrack. `LFSEndpointFinder` resolves download and upload endpoints (`lfs.url`, `remote.<name>.lfsurl`, upload `lfspushurl` / `pushurl`, `insteadOf`, and `https` / `ssh` / scp / `file` derivation, keeping SSH metadata for a later transfer). `LFSClient` applies `http.<url>.extraHeader` and, once access is not `none`, credentials from the URL, then `~/.netrc`, then the caller's `CredentialProvider` (the callback `GitClient` already takes; `GitCommand` fills it from the environment). A 401 selects `basic` and retries. `GitCommand` exposes `lfs {version,env,pointer,install,uninstall,track,untrack,fetch,push,pre-push}`; version identifies the SwiftPorts/Swift runtime, and env reports ordered endpoints, paths and configuration without network access. Opt-in `GitLFSKit.installFilter()` registers streaming clean and queue-backed smudge at executable startup: add stages exact pointers, local/server checkout and clone restore content with clean status, and git-lfs 3.7.1 subprocess oracles cover configuration, remote selection and failure diagnostics (#232). Streams use bounded buffers; GitKit/libgit2 still buffer smudge input, add output and status/diff worktree hashing. Paths go through `Shell.authorize`. No ArgumentParser in the SDK; builds on Android (its tests don't — BoringSSL). See [Docs/GitLFS.md](Docs/GitLFS.md). |

`git lfs ls-files` is also available, with ref/history selection, explicit
include/exclude filters, and text, debug, or JSON output.
`git push` uploads LFS objects first when the effective pre-push hook is
git-lfs's (read, never run; `--no-verify` skips it); see Docs/GitLFS.md.

`SSHKeygenCommand` / `ssh-keygen` shares SSHKit's key material: Ed25519 and
ECDSA key generation (`-t`, `-b`, `-f`, `-N`, `-C`, `-q`), public keys (`-y`),
fingerprints (`-l`), and SSHSIG `-Y sign / verify / find-principals /
check-novalidate`. Registered in `SwiftPortsCommands`. Agent signing,
certificates, RSA and binary KRL revocations remain unsupported.

Issue #349 adds two ways for a host to hand SSHKit keys without key files:
- **Supplied identities.** An `SSHIdentityProvider` (per host →
  `[SSHPrivateKey]`, e.g. `SSHPrivateKey(p256Key:)`) feeds `SSHClient.connect`,
  `GitKitSSH.install(identityProvider:)` and the `ssh` port
  (`SSHExecutable.identityProvider`). Keys are ordered like OpenSSH's
  `pubkey_prepare` orders agent keys, and `IdentitiesOnly` is honored.
- **External identities.** `SSHExternalIdentity` (P-256 public key, comment,
  `sign(data)`) never hands SSHKit the private key. It backs `SSHAgentServer`,
  a read-only `ssh-agent` on a Unix socket for system OpenSSH, and
  `SSHSignature(signing:namespace:identity:)` for SSHSIG. The server's
  `onSignature` reports each request's key fingerprint, client pid and outcome,
  never the data to be signed (issue #358).

SSHKit has no Keychain code, and `InMemorySSHExternalIdentity` is for tests.
The agent server is not available on Windows. See Docs/SSH.md.

`SSHTestSupport` (library product, `Tests/SSHTestSupport`, macOS/Linux,
dropped on Android like `GitLFSTestSupport`) is the shared throwaway-`sshd`
fixture: `ThrowawaySSHD.start(authorizingPublicKeyPath:)` / `stop()` (nil when
there is no `sshd`), `ThrowawaySSHIdentity.generate(in:)`, a pinned
`knownHostsLine()` and `writeSSHConfig(to:alias:…)`. `SSHKitTests`,
`GitKitSSHTests` and `GitLFSKitTests` use it; link it only from test targets.

## Fidelity — the rule that overrides everything else

Every port here is a **faithful reimplementation of one specific reference
tool**. It must match that reference's *observable behavior* — commands, flags,
output, exit codes, and (for the SDKs) API endpoints, payloads, field names,
states, pagination, and error handling — and it must **not add anything the
reference doesn't have**: no extra models, endpoints, flags, validation, enum
cases, or convenience helpers beyond the original.

Over-implementation is a **defect, not a bonus** — it makes the port diverge
from upstream, harder to validate against it, and harder to keep in sync. When
you add or review a change, check every new type / method / flag / endpoint
against the reference source (below); **if it exceeds what the reference does,
cut it.** A genuinely useful convenience layer belongs in the **consuming app**
(e.g. MissionControl), built on top of the faithful port — never inside the
port itself.

Adapt *idiom* to Swift (Codable, ArgumentParser, Swift Testing) but never
*scope*. Matching Swift conventions is not license to add features.

## Reference implementations

Each port mirrors one upstream tool; when behavior is unclear the upstream
source is the authority — **read it, don't guess.**

| Port | Original | Upstream source |
|------|----------|-----------------|
| `GitHub` / `gh`      | GitHub CLI (`gh`)   | <https://github.com/cli/cli> · Go |
| `GitLab` / `glab`    | GitLab CLI (`glab`) | <https://gitlab.com/gitlab-org/cli> · Go |
| `git` / `GitCommand` | Git                 | <https://github.com/git/git> · C — output/exit-code parity |
| `rg` / `RipgrepKit`  | ripgrep             | <https://github.com/BurntSushi/ripgrep> · Rust |
| `fd` / `FdKit`       | fd                  | <https://github.com/sharkdp/fd> · Rust |
| `glam` / `GlamKit`   | glamour             | <https://github.com/charmbracelet/glamour> · Go |
| `zip` / `unzip`      | Info-ZIP            | <https://infozip.sourceforge.net> · C |
| `sqlite3` / `SQLiteKit` | SQLite shell     | <https://sqlite.org> · C |
| `GitLFSKit`          | Git LFS (`git-lfs` ≥ 3.x; `lfsapi`, `config`, `creds`) | <https://github.com/git-lfs/git-lfs> · Go |
| `SigstoreKit` (`gh attestation`) | sigstore-go v1.4.0 (`verify`, `bundle`, `root`, `tuf`) as gh 2.104.0 uses it | <https://github.com/sigstore/sigstore-go> · Go |
| `ssh` / `SSHKit`     | OpenSSH client (`ssh(1)`, `ssh_config(5)`, `known_hosts(5)`) | <https://github.com/openssh/openssh-portable> · C |

On the maintainer's always-on dev machine the two forge CLIs are cloned locally
for fast `grep`/`rg` against the original Go: `gh` → `~/Developer/Others/cli`,
`glab` → `~/Developer/Others/gitlab/cli`. Ground endpoints, payloads, field
names, and states in that source **before** adding anything.

## Build, test, run

```bash
swift build                              # builds everything
swift test                               # all targets, all tests (156 today)
swift run gh ...                         # GitHub CLI
swift run glab ...                       # GitLab CLI
swift run git ...                        # libgit2-backed git CLI
swift run zip ...                        # zip(1)
swift run unzip ...                      # unzip(1)
swift run rg ...                         # ripgrep-compatible code search
swift run fd ...                         # fd-compatible file finder
swift run glam ...                       # Markdown → ANSI renderer
swift run sqlite3 ...                     # SQLite shell (vendored amalgamation)
```

`swift build -c release` produces optimized binaries under
`.build/release/`.

## CI

GitHub Actions workflow at `.github/workflows/swift.yml` runs on push
to `main` and PRs. Matrix:

- **macOS** — `xcode-27` runner (Xcode 27.0, Swift 6.4), `swift build && swift test`
- **iOS** — same runner, unfiltered `build-for-testing` of the auto-generated
  `SwiftPorts-Package` scheme for a generic iOS device, then simulator build
  and execution of `SIMULATOR_TEST_TARGETS` in `Scripts/ci-ios-simulator.py`.
  New test targets with iOS-dependent behavior must be added to that selection;
  unlisted targets compile for iOS but do not run on the simulator. See
  [Docs/iOS-CI-Coverage.md](Docs/iOS-CI-Coverage.md).
- **Linux** — `swift:6.4.2-jammy` container, full `swift build && swift test`
- **Windows** — `windows-latest` + `SwiftyLab/setup-swift` (Swift 6.4.2), full
  `swift build --build-tests` + `swift test` (libgit2 C deps via vcpkg)
- **Android** — `ubuntu-latest` + `skiptools/swift-android-action` (Swift 6.4.2, which has a 26.04 host toolchain);
  cross-builds the **SDK libraries** and **runs their test suites** on an
  x86_64 emulator (283 tests / 43 suites). The ArgumentParser
  command/executable layer is dropped on Android (keyed on
  `TARGET_OS_ANDROID` in `Package.swift`) to dodge a spurious
  explicit-module scanner cycle, and `GitHubTests` is dropped because it
  links a C++ target (BoringSSL) that pollutes the cross-link. Full
  rationale + the ArgumentParser decouple: [Docs/Android.md](Docs/Android.md).

All five jobs are required — none use `continue-on-error`, so any failure
blocks the PR. Two Android rules for new targets:
- SDK libraries must stay **ArgumentParser-free** (it lives in the
  `<X>Command` layer): pulling ArgumentParser into a base lib like
  ForgeKit/ShellKit drags it onto every SDK module graph and re-triggers
  the scanner cycle. New ArgumentParser command/exec/argv-test targets —
  **or any test target that links a C++ SwiftPM target** — go in
  `androidDroppedTargets`.
- Don't put `pkgConfig:` on a system library the Android build links
  (host pkg-config pollutes the cross-link with host paths); rely on the
  modulemap's `link`. Gate NDK-absent C libs (bz2/lzma/zstd/lz4) to
  `[.macOS, .linux, .windows]`, and `pthread` to `[.linux]` (Bionic folds
  it into libc).

## Layout — umbrella convention

A port is either:

- **Pure library** — flat folder `Sources/<Name>/`, one library target.
- **Library + binaries** — umbrella folder `Sources/<Umbrella>/` containing:
  - `Lib/` — the SDK library target, named `<Umbrella>` (e.g. `ZipKit`, `GitHub`).
  - `<X>Command/` — one library target per binary, holding the
    AsyncParsableCommand types (top-level + every subcommand). Library
    target so SwiftBash and other consumers can import it across
    packages and extend the Command struct.
  - `<x>/` — one executable target per binary, a four-line `Entry.swift`
    `@main` wrapper that delegates to `<X>Command.main()`.

The three layers form a one-way dependency chain:
`<x>` exec → `<X>Command` lib → `<Umbrella>` SDK lib → `ForgeKit` (when
applicable). The SDK lib has zero `ArgumentParser` dependency.

```
Sources/
  ForgeKit/                          flat library — no umbrella
    IO/, Git/, Secrets/

  ZipKit/                            Info-ZIP umbrella — 1 SDK + 2 binaries
    Lib/                                target "ZipKit"
    ZipCommand/                         target "ZipCommand"
    UnzipCommand/                       target "UnzipCommand"
    zip/                                target "zip"   (exec)
    unzip/                              target "unzip" (exec)

  GitHub/                            gh umbrella — 1 SDK + 1 binary
    Lib/                                target "GitHub"      (no ArgumentParser dep)
    GhCommand/                          target "GhCommand"   (Subcommands/, glue)
    gh/                                 target "gh"          (exec)

  GitLab/                            glab umbrella — same shape as GitHub
    Lib/                                target "GitLab"      (no ArgumentParser dep)
    GlabCommand/                        target "GlabCommand" (Subcommands/Issue/, glue)
    glab/                               target "glab"        (exec)

  SwiftGit/                          libgit2-backed GitClient + git CLI
    Lib/                                target "SwiftGit"    (Libgit2GitClient)
    GitCommand/                         target "GitCommand"  (Subcommands/, Subcommands/Remote/)
    git/                                target "git"         (exec)

Tests/
  ForgeKitTests/      — IO, Git, Secret store primitives (folded into GitHubTests today)
  ZipKitTests/        — Archive round-trips, GlobMatcher
  ZipTests/           — ZipCommand argv (depends on "ZipCommand")
  UnzipTests/         — UnzipCommand argv (depends on "UnzipCommand")
  GitHubTests/
    Fixtures/         — captured GitHub API JSON
    *Tests/           — SDK decode, networking mocks, OAuth, Configuration,
                       command parsing — depends on "GitHub", "GhCommand",
                       "ForgeKit"
  GitLabTests/
    Fixtures/         — captured GitLab API JSON
    *Tests/           — SDK decode, RepositoryReference parsing, Configuration,
                       IssueArgument parsing — depends on "GitLab",
                       "GlabCommand", "ForgeKit"
  SwiftGitTests/      — Libgit2GitClient + Credentials bridge round-trips
                       (depends on "SwiftGit", "ForgeKit")
  GitCommandTests/    — git argv parsing (depends on "GitCommand")
```

## Naming conventions

| Kind | Folder | Target name | Product / Binary |
|------|--------|-------------|------------------|
| SDK library | `<Umbrella>/Lib/` | `<Umbrella>` (PascalCase, matches umbrella) | `.library(name: <Umbrella>)` |
| Command library | `<Umbrella>/<X>Command/` | `<X>Command` (PascalCase) | `.library(name: <X>Command)` |
| Executable | `<Umbrella>/<x>/` | `<x>` (lowercase, matches binary) | `.executable(name: <x>)` |
| Standalone library | `<Name>/` (flat) | `<Name>` | `.library(name: <Name>)` |

- **One declaration per file.** `Type+Concern.swift` extensions for
  splitting big types.
- File basenames must be **unique within a target**. SwiftPM's build
  output uses the basename for `.o` files; duplicates collide.
- Lowercase exec folders sit alongside PascalCase lib folders without
  case-folding collisions on macOS's case-insensitive filesystem
  (because the names don't share a prefix).

## Conventions inherited across all ports

- **Models are Codable structs**, one per file. Decoder is configured
  centrally via `JSONDecoder.gitHub()` style factories
  (snake_case → camelCase, ISO 8601 dates, base64 data).
- **ArgumentParser** for every CLI. `AsyncParsableCommand` for
  anything that does I/O; sync `ParsableCommand` for the very few
  pure-string subcommands. Lives in the `<X>Command` library, never
  in the SDK lib or the exec target.
- **Tests with Swift Testing** (`@Test`, `#expect`, `#require`) — not
  XCTest.
- **Test fixtures go in `TestTemporaryDirectory.root`**
  (`SwiftPortsTestSupport`, issue #340): one directory per test process
  under `$TMPDIR`, removed at exit; a `ScopedTemporaryDirectory` goes
  with its last reference. Not `FileManager.default.temporaryDirectory`
  or `NSTemporaryDirectory()`, which ignore `$TMPDIR` on macOS.
- **HTTP via `swift-http-types`** + `URLSession` from
  `HTTPTypesFoundation`. Mocked in tests with a `URLProtocol` subclass
  registered on an `URLSessionConfiguration`.
- **No `Process` shellouts** anywhere except in clearly-marked
  Mac/Linux-only paths. The `GitClient` protocol exists specifically
  so iOS / sandboxed embedders can inject `NoGitClient`.

## SwiftBash consumption

SwiftBash registers a port's whole top-level command as a Bash builtin
via a one-line conformance against the `<X>Command` library target:

```swift
import UnzipCommand
import BashInterpreter
import ArgumentParser

extension UnzipCommand: ParsableBashCommand {
    public mutating func execute() async throws -> ExitStatus {
        do { try await self.run(); return .success }
        catch let code as ExitCode { return ExitStatus(rawValue: Int(code.rawValue)) }
    }
}
```

The same pattern works for the deep multi-subcommand CLIs:

```swift
import GhCommand
extension GhCommand: ParsableBashCommand { … }
```

Registering `GhCommand` makes the entire subcommand tree
(`gh issue list`, `gh pr view`, `gh auth status`, …) addressable as
one Bash builtin — argv parsing dispatches into the AsyncParsableCommand
graph automatically.

The conformance lives in SwiftBash; the implementation lives here. No
cycle. SwiftBash never depends on an executable target.

## GitLab / `glab` specifics

Detailed status, command inventory, and GitLab-specific conventions:
see [Docs/GitLab.md](Docs/GitLab.md). Today's surface: full `glab
issue` (list / view / create / update / close / reopen / note /
subscribe / unsubscribe / delete / board {list / view / create /
delete}), full `glab mr` (list / view
/ create / update / close / reopen / merge / approve / unapprove / note
/ subscribe / unsubscribe / checkout / diff / delete), `glab ci` (list
/ view / trace / status / retry / cancel / trigger / run / lint), `glab repo`
(view / list / create / clone / fork / archive / unarchive / edit / delete),
`glab release` (list / view / create / delete / download), `glab tag` (list /
create / delete), `glab variable` (list / set / unset), `glab label`
(list / create / delete), `glab api`
(generic authenticated REST request, with -F/-f field flags), and
`glab auth` (status / login / logout / token, PAT-based).

## GitHub / `gh` specifics

Detailed status, command inventory, and GitHub-specific conventions:
see [Docs/GitHub.md](Docs/GitHub.md).

Quick highlights:
- `auth login [--web] [--clipboard]` runs the OAuth device flow
  (covered by `Docs/OAuthAppSetup.md` for the publish-time client-ID
  swap).
- Token resolution: `GH_TOKEN > GITHUB_TOKEN > Keychain >
  ~/.config/gh/hosts.yml.oauth_token`.
- Repo inference from cwd via `git remote get-url origin`
  (`ProcessGitClient`, in `ForgeKit`).
- Adopts `swift-configuration`, `swift-http-types`, `swift-crypto`,
  `Yams`, Apple's `Security` framework.

## Adding a new port

1. Decide pure-library or library + binary.
2. **Pure library**: add `Sources/<Name>/` directly with a `.target`
   entry in `Package.swift` and a matching `.library` product.
3. **Library + binary**:
   - Create `Sources/<Umbrella>/Lib/`, `<X>Command/`, and `<x>/`.
   - Add three targets in `Package.swift`: `.target(name: <Umbrella>,
     path: "Sources/<Umbrella>/Lib")`, `.target(name: <X>Command, path:
     "Sources/<Umbrella>/<X>Command", dependencies: [<Umbrella>,
     ArgumentParser])`, `.executableTarget(name: <x>, path:
     "Sources/<Umbrella>/<x>", dependencies: [<X>Command])`.
   - Add three products: `.library(name: <Umbrella>)`, `.library(name:
     <X>Command)`, `.executable(name: <x>)`.
4. Add tests under `Tests/<X>Tests/`.
5. Update this AGENTS.md's table.
6. If SwiftBash should adopt it, the conformance + registration
   happens there against the `<X>Command` library.

## Skipped / out of scope

For the GitHub port specifically: `codespace ssh` (dev-tunnels + PTY),
`extension install` (Go-binary plugin model), web-OAuth flow (browser +
localhost listener; device flow is sufficient). `gh attestation` supports
files and container-image subjects (`oci://`), including registry bundle lookup
with `verify --bundle-from-oci`.
