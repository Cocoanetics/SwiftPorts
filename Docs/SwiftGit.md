# SwiftGit

In-process git client backed by libgit2 1.9.x via the
[ibrahimcetin/libgit2](https://github.com/ibrahimcetin/libgit2)
SwiftPM package. Drop-in replacement for `Process`-based git
shellouts; works on macOS / iOS / Linux without needing the system
`git` binary on `$PATH`.

## Module layout

The umbrella folder is `Sources/SwiftGit/` so the lowercase `git`
exec target doesn't case-fold-collide with the SDK lib name on
macOS's case-insensitive filesystem.

| Target | Purpose |
|---|---|
| `SwiftGit` | The SDK library — `import SwiftGit`. Provides the canonical `GitClient` concrete type plus the `ForgeKit.GitClient` protocol conformance. |
| `GitCommand` | `AsyncParsableCommand` types for the CLI. SwiftBash extends `GitCommand` to register the whole tree as a Bash builtin. |
| `git` | Executable wrapper, four-line `Entry.swift`. |

## SDK API surface

Everything is on `SwiftGit.GitClient`. Construct with an optional
working directory (default = cwd) and an optional `CredentialProvider`
closure for HTTPS / SSH auth.

```swift
import SwiftGit

let client = GitClient(
    workingDirectory: URL(fileURLWithPath: "/path/to/repo"),
    credentials: CredentialProviders.token(myToken))
```

### Reads

GitKit 2.12.0's streaming filter API is re-exported through SwiftGit. LFS hosts
opt into registration with `GitLFSKit.installFilter()` before operations; the
`git` executable does this at startup. Clients and command initializers do not.
An internal callback context captures the outer operation's shell, credentials,
effective environment config and include gate. Filter metadata clients open
their own handles at `GitFilterSource.gitDirectory` within that isolation scope,
serialize accesses, and retain sandbox/include authorization. They cannot run
checkout, stage files or reacquire the global lock, and are revoked on return.
See [GitLFS.md](GitLFS.md#filter-registration-230-part-1-of-192) for scope.

| Method | Maps to |
|---|---|
| `remoteURL(named:)` | `git remote get-url <name>` |
| `remoteList()` | `git remote` |
| `remoteExists(named:)` | helper — `branch.<x>.remote` lookup |
| `currentBranch()` | `git rev-parse --abbrev-ref HEAD` |
| `upstreamBranch(of:)` | `git rev-parse --abbrev-ref <local>@{upstream}` |
| `localBranches()` | `git branch` |
| `references(matching:)` → `[ReferenceEntry]` | refs under `refs/` (branches, remotes, tags, notes, stash). Not the `HEAD` pseudoref |
| `tagList(pattern:)` / `tagDetails(pattern:)` | `git tag [-l <pattern>]` / `-n` |
| `resolveOID(_:)` | `git rev-parse <spec>` |
| `gitDir()` / `toplevel()` / `isInsideWorkTree()` | `git rev-parse --git-dir / --show-toplevel / --is-inside-work-tree` |
| `indexedPaths()` | `git ls-files` |
| `status()` → `StatusReport` | `git status` (verbose / `-s` / `--porcelain` / `-sb`) |
| `log(_:)` → `[LogEntry]` | `git log` with start / exclude / pathspec / count |
| `revList(starts:excludes:)` → `[String]` | `git rev-list <commit>...` full commit ids in the default walk order. An empty start list is an error (`log()` keeps its own order) |
| `diff(_:format:paths:contextLines:)` | `git diff` (patch / stat / shortstat / numstat / raw / name-only / name-status), supports `<a>..<b>` ranges |
| `diffIndex(ref:cached:refresh:)` → `[DiffIndexEntry]` | `git diff-index [-M] [--cached] <ref>`. `refresh` (default false) is `git update-index --refresh` before an uncached diff: stat metadata is rewritten only when the raw work-tree bytes match the stage-zero index entry, so a stat-only touch disappears and a same-size edit stays. Full ids, modes, source and destination paths, status. Renames at 50%, copies off. Unborn `HEAD` is the empty tree |
| `refreshIndex(paths:)` | Stat-only `git update-index -q --refresh` for repository-relative paths. Hashes through clean filters without writing objects; refreshes metadata only when content and mode match the stage-zero entry. Skips missing, unmerged, skip-worktree and assume-unchanged entries. Smudged LFS files stay stale without the LFS clean filter registered |
| `mergeBase(_:_:)` | `git merge-base <a> <b>` |
| `canResolveRef(_:)` | safe-probe form of `resolveOID` |
| `blame(path:)` → `[BlameHunk]` | `git blame <path>` |
| `configGet/Set/Unset/List(scope:)` | `git config --local/--global/--system` |
| `commitDetailed(...)` | `git commit` with full diff stats + author/committer split |
| `describe(committish:tags:abbrev:dirty:)` | `git describe [--tags] [--dirty] [--abbrev <n>]` |
| `lsTree(treeish:recursive:)` → `[TreeEntry]` | `git ls-tree [-r] <treeish>` |
| `treeBlobs(of:prefix:)` / `commitTime(of:)` | recursive tree blob walk / commit timestamp backing `git archive` |
| `objectMetadata(of:)` / `catFileBlob(_:)` | `git cat-file -t/-s` and `-p` (blobs) |
| `reflog(refName:)` → `[ReflogEntry]` | `git reflog [<ref>]` |
| `apply(diff:location:)` | `git apply [--cached, --index]` |
| `worktreeList()` → `[GitWorktreeInfo]` | `git worktree list` |

### Writes

| Method | Maps to |
|---|---|
| `initRepository(bare:initialBranch:reinit:)` | `git init [--bare] [-b <branch>]` |
| `clone(url:directory:depth:singleBranch:branch:)` | `git clone [--depth N] [--single-branch] [--branch <name>] <url> [<dir>]` |
| `fetch(remote:refspecs:depth:prune:)` / `unshallow(remote:refspecs:prune:)` | `git fetch [--depth N\|--unshallow] [--[no-]prune] <remote> [<refspec>…]`: one fetch, so a negative `^<ref>` excludes what the others match; no refspecs fetch what the remote is configured to fetch (else its `HEAD`); a relative path, typed or a configured remote's URL, is relative to the top of the work tree, as in git, and `From` and `FETCH_HEAD` show it as typed or configured. `fetch(remote:refspec:…)` takes one |
| `pull(...)` / `pullRebase(...)` | `git pull` / `git pull --rebase` |
| `push(remote:refspecs:setUpstream:)` → pushed refspecs | `git push [-u] <remote> [<refspec>…]`: one push, patterns, `:` (matching branches) and negative `^<ref>` included; no refspecs push `remote.<name>.push`; a relative path, typed or a configured URL or push URL, is relative to the top of the work tree, `To` and `failed to push some refs to '…'` show it as typed or configured, and `-u` records it as typed. Refs git would refuse are left out and reported as GitKit's `PushRejectedError` once the rest went through; `git push` turns it into git's verdict and advice. `push(remote:refspec:setUpstream:)` takes one |
| `quiet = true` (property) | `-q` / `--quiet` for `clone`, `fetch`, `pull` and `push`: no progress lines or per-ref summaries |
| `add(paths:)` | `git add -A` (empty paths) / `git add -- <paths>` |
| `commit(message:author:allowEmpty:)` | `git commit` |
| `merge(ref:fastForward:message:author:)` / `mergeContinue(...)` | `git merge` (--ff / --no-ff / --ff-only) / `git merge --continue` |
| `rebase(upstream:onto:author:)` | `git rebase <upstream> [--onto <onto>]` |
| `rebaseContinue / rebaseSkip / rebaseAbort` | `git rebase --continue / --skip / --abort` |
| `cherryPick(_:author:)` / `cherryPickContinue / cherryPickAbort / cherryPickSkip` | `git cherry-pick` family |
| `checkout(ref:)` | `git checkout <ref>` |
| `checkoutNewBranch(name:startPoint:force:)` | `git checkout -b/-B <name>` |
| `checkoutPaths(_:)` / `checkoutPaths(_:from:)` | `git checkout -- <paths>` / `git checkout <ref> -- <paths>` |
| `reset(to:mode:)` / `reset(paths:from:)` | `git reset --soft/--mixed/--hard` / `git reset HEAD <paths>` |
| `addRemote(name:url:)` / `remoteDelete / remoteRename / remoteSetURL` | `git remote add / remove / rename / set-url` |
| `branchDelete(name:force:)` / `branchRename(...)` | `git branch -d/-D / -m/-M` |
| `tagCreate(name:target:force:)` / `tagCreateAnnotated(...)` / `tagDelete(name:)` | `git tag` family |
| `verifyTag(_:inTagNamespace:)` | `git verify-tag` / `git tag -v` — OpenPGP verification through `gpg.program` / `gpg.openpgp.program`, SSH verification through `gpg.ssh.program` (`ssh-keygen -Y find-principals` / `verify`) against `gpg.ssh.allowedSignersFile` and `gpg.ssh.revocationFile` (launched via the shell's `ProcessLauncher`; x509 is reported unsupported); signed tags in merge / pull messages carry the verification, commented |
| `verifyCommit(_:)` / `commitSignatureCheck(_:)` | `git verify-commit`, `log --show-signature` and the `%G` placeholders — the commit's `gpgsig` and payload from GitKit's `commitSignatures`, checked by the verifier `verifyTag` uses |
| `mergeSignatureVerdict(_:checkTrust:)` | `git merge` / `git pull --verify-signatures` (and `merge.verifySignatures`) — git's `verify_merge_signature`: good / untrusted / bad / no signature, with the commit's unique abbreviation and the signer; `check_trust` is off once `gpg.minTrustLevel` is set |
| `mergeTags(_:)` | the `mergetag` lines of `log` / `show --show-signature` — git's `show_mergetag`: each tag read from the commit itself (no tag object needed), described as `merged tag` / `parent #n, tagged` / `names a non-parent` / `malformed mergetag`, its signature checked by the verifier `verifyTag` uses |
| `sign:` on `commitDetailed`, `merge`, `octopusMerge`, `cherryPick`, `rebase` (and their continue/skip), `tagCreateAnnotated`; `tagSignMode(sign:keyID:annotate:message:)` | `-S[<keyid>]` / `--no-gpg-sign` / `tag -s` / `-u`: `.config` is resolved here from `commit.gpgsign`, `tag.gpgsign` and `tag.forceSignAnnotated` (the same config stack: `-c`, `GIT_CONFIG_*`) into an explicit GitKit `SignMode`. Every `Repository` the client opens gets a `ShellSigner`, which does git's `sign_buffer` (`ssh-keygen -Y sign` for `gpg.format=ssh`, `<program> --status-fd=2 -bsau <key>` for openpgp / x509) through the shell's `ProcessLauncher` and sandbox; GitKit's `Process`-based fallback signer is switched off |
| `move(from:to:)` / `remove(paths:keepWorktree:force:)` | `git mv` / `git rm` |
| `stashSave(message:author:flags:)` / `stashApply / stashPop / stashDrop / stashList / stashClear / stashShow / stashBranch` | `git stash` family |
| `worktreeAdd(path:branch:force:)` / `worktreeRemove(name:force:)` | `git worktree add/remove` |

### Auth

`CredentialProvider` is a `@Sendable (URL, String?, CredentialKind) -> Credentials?`
closure invoked by libgit2's transport layer. Returning `nil`
yields `GIT_PASSTHROUGH` (-30) so libgit2 surfaces a clean auth
error rather than treating us as the authority that aborted.

`Credentials` cases:
- `.userPassword(username:password:)` — HTTPS basic auth
- `.token(_:username:)` — sugar for HTTPS token auth, defaults to `x-access-token`
- `.sshKey(username:publicKey:privateKey:passphrase:)` — SSH key files
- `.sshAgent(username:)` — defer to ssh-agent
- `.username(_:)` — only the username (used when SSH transport asks for it)
- `.default` — Negotiate / NTLM via OS facilities

`CredentialProviders.token(_:)` is a ready-made provider for the
common GitHub / GitLab token case.

### Progress

`fetch` / `clone` / `push` install all five callback slots libgit2
exposes:

- `sideband_progress` — server-side `remote: …` lines
- `transfer_progress` — `Receiving objects: …%` (throttled to 1% increments)
- `update_refs` — per-ref `<old>..<new>  <ref>  -> <tracking>` lines, accumulated and flushed as a `From <url>` block after the network op
- `pack_progress` — `Counting/Compressing objects: …` for push
- `push_transfer_progress` — `Writing objects: …%`
- `push_update_reference` — per-ref `[new branch]` / `[rejected]`
  summary, accumulated and flushed as a `To <url>` block

Local-URL detection (`file://`, bare paths) suppresses the
transfer / sideband / pack noise to match real git's local-transport
behaviour. Per-ref summary still emits.

## CLI surface

The `git` binary covers the everyday surface. Output and exit-code
semantics mirror real git for every supported case (verified via
side-by-side `diff` against `/usr/bin/git`).

```
git clone [--depth N] [--single-branch] [--branch <name>] / fetch [--depth N|--unshallow] / pull [--rebase] [--[no-]verify-signatures] / push
git checkout {-b/-B/--/<ref> --}
git switch [-c/-C] / restore [--staged] [--source]
git add [-A] [-f] / commit [-m] [--allow-empty] [--author "Name <email>"]
           [-S[<keyid>] / --gpg-sign[=<keyid>] / --no-gpg-sign]
git reset {--soft, --mixed, --hard} [<commit>] [[--] <paths>]
git status {-s, --porcelain, -b}
git diff [--cached] [--stat / --shortstat / --numstat / --raw /
          --name-only / --name-status] [-U<n>]
         [<a>..<b> / <a>...<b>] [-- <paths>]
git log [--oneline] [--format <tmpl>] [--stat] [-p] [-<n>] [--[no-]show-signature]
        [<ref>] [<a>..<b>] [-- <paths>]      (%G? %GS %GK %GF %GP %GT %GG)
        (--show-signature also shows each mergetag and its signature)
git show [--[no-]show-signature] [<commit-or-tag>]
git rev-parse [--short / --abbrev-ref / --is-inside-work-tree /
               --git-dir / --show-toplevel] <specs>...
git ls-files
git blame <path>
git mv <src> <dst>
git rm [--cached] [-f] <paths>...
git clean [-f] [-n] [-d] [<paths>...]
git config [--global / --system / --local] [--show-origin]
           [--get <name> [<value-pattern>] / --unset <name> [<value-pattern>] /
            --list / -l / <name> [<value>]]
git stash {push, list, apply, pop, drop, clear, show, branch}
git tag {-a -m, -s, -u <keyid>, --no-sign, -d, -l, -n, -f, -v}
git verify-tag {-v, --raw}
git verify-commit {-v, --raw}
git remote {-v, add, get-url, set-url, remove, rename}
git branch {-d, -D, -m, -M, --show-current, --upstream}
git merge {--ff, --no-ff, --ff-only, -S[<keyid>], --no-gpg-sign, --[no-]verify-signatures}
git rebase {<upstream>, --continue, --skip, --abort, --onto, -S[<keyid>], --no-gpg-sign}
git cherry-pick {<commit>, --continue, --skip, --abort, -S[<keyid>], --no-gpg-sign}
git version
```

### Argv preprocessing

`GitCommand.preprocess(_:)` rewrites real-git shorthands before
ArgumentParser sees them. The standalone executable and embedded
ShellKit command registry both call the same hook:

- `-U<n>` → `-U <n>` (diff context lines)
- `-<n>` → `-n <n>` (log count limit, `git log` only)
- bare `--color` → `--color=always` (`git diff` / `git status`)
- `-S[<keyid>]` / `--gpg-sign[=<keyid>]` / `--no-gpg-sign` → tagged
  `--gpg-sign=+<keyid>` / `--gpg-sign=-` values, last one winning
  (`commit`, `merge`, `cherry-pick`, `rebase`, `pull`)

ArgumentParser's `customShort` doesn't natively support attached
short-option-with-value forms for typed options.

## Side-by-side parity testing

Most commands have a `byte-identical-to-real-git` test. The pattern:

```swift
let ours = try await SwiftGit.GitClient(workingDirectory: dir)
    .status().shortFormat(branchHeader: true)
let theirs = try runGit(["status", "-sb"], in: dir)
#expect(ours == theirs)
```

For commands with variable output (SHAs, dates) we sed-strip those
parts before diffing. Where libgit2's behaviour diverges from real
git by design (e.g. local-clone progress), we suppress the diff and
document the gap instead of fighting it.

## SwiftBash registration

`GitCommand` is the parsable root — registering it makes the entire
subcommand tree (`git status`, `git stash list`, `git rebase
--abort`, …) addressable as a single Bash builtin:

```swift
import GitCommand
import BashInterpreter
import ArgumentParser

extension GitCommand: ParsableBashCommand {
    public mutating func execute() async throws -> ExitStatus {
        do { try await self.run(); return .success }
        catch let code as ExitCode { return ExitStatus(rawValue: Int(code.rawValue)) }
    }
}
```

## Caveats

- HTTPS auth uses libgit2's built-in HTTP parser + SecureTransport on Apple platforms; OpenSSL-dynamic on Linux. Neither path honours `~/.gitconfig`'s `credential.helper` — token-bearing pushes need the token in the URL or via the `CredentialProvider` callback.
- SSH auth uses `GIT_SSH_EXEC` (system `ssh` binary). Won't work on iOS / sandboxed embedders.
- `git rebase -i` (interactive todo file) — libgit2 has no driver. Skipped.
- `git log --graph` — ASCII rendering is fiddly, libgit2 has no helper. Skipped.
- `git diff --color` / `--word-diff` — libgit2 has no colorizer / word-tokenizer. Skipped.
- `--ahead-behind` annotations on status / branch listing — would need `git_graph_ahead_behind` per ref. Possible follow-up.
- `git rebase --interactive`, `git submodule`, `git worktree lock/move/prune/repair/unlock`, `git bisect`, `git filter-branch` — out of scope.

## Sandbox and the host's system gitconfig

In a rooted sandbox, libgit2's SYSTEM config level is disabled by default
(`SET_SEARCH_PATH(SYSTEM, "")`): the host's `/etc/gitconfig` can set credential
helpers and include paths outside the sandbox. This covers every command in a
repository and unscoped `git config` reads outside one; an explicit
`git config --system` on the host's file is refused by `Shell.authorize`.

An embedder opts in by binding `GitSandboxPolicy.allowsHostSystemConfig` around
the commands that should read it:

```swift
await GitSandboxPolicy.$allowsHostSystemConfig.withValue(true) { … }
```

`GIT_CONFIG_NOSYSTEM=1` still leaves the system level out. Without a sandbox
nothing changes. There is no `git` CLI flag for this.

## The environment's config

The shell's `HOME`, `XDG_CONFIG_HOME`, `GIT_CONFIG_GLOBAL`,
`GIT_CONFIG_SYSTEM`, `GIT_CONFIG_NOSYSTEM` and `GIT_CONFIG_COUNT` /
`GIT_CONFIG_KEY_<n>` / `GIT_CONFIG_VALUE_<n>` change what every command reads
(commit identity included), sandbox or not, not only `git config --global`:

- `HOME` / `XDG_CONFIG_HOME` (the shell's, else the process's without a
  sandbox) point libgit2's global and XDG search at them.
- `GIT_CONFIG_GLOBAL` replaces `~/.gitconfig` *and* the XDG file; a relative
  name is the shell's working directory's, and `--show-origin` prints it as
  typed. `/dev/null` or an empty value leaves both out.
- `GIT_CONFIG_SYSTEM` names the system file, unless `GIT_CONFIG_NOSYSTEM` is
  true. A sandbox reads it only inside its root (or with
  `allowsHostSystemConfig`); a file a sandbox may not read is left out, as the
  host's own is. A `GIT_CONFIG_GLOBAL` file outside the root is a denial
  (`/dev/null` excepted). Each `[include]` / `[includeIf]` path libgit2 opens
  is authorised through the sandbox (GitKit 2.9.0); a path outside the root
  is a denial.
- `GIT_CONFIG_COUNT` entries are the highest level, shown by `--show-origin`
  as `command line:`. What git can't parse stops the command with git's
  `fatal: unable to parse command-line config`.
- `include.path` and `includeIf.<condition>.path` among them (`-c` or
  `GIT_CONFIG_*`) read their file in its place among the entries, through
  GitKit 2.20's `CommandLineConfig`: `gitdir:`, `gitdir/i:` and `onbranch:`
  are decided for each repository opened (false without one), and
  `hasconfig:remote.*.url:` against every URL git would see. A file is asked
  of the sandbox only when git would read it (a `hasconfig` target always is).
  A relative `gitdir:./` condition prints git's
  `error: relative config include conditionals must come from files`, once
  per invocation (git repeats it for each time it reads the config). A
  valueless or unexpandable target whose condition holds is not yet git's
  error (Cocoanetics/GitKit#118), nor is the include-depth message
  (Cocoanetics/GitKit#119). Writes never go to a file one of them reads.

libgit2 reads none of these itself, so `Libgit2Sandboxing` switches off the
levels they replace and `GitClient.installEnvironmentConfig` adds the file or
entries to the open config. GitKit's `Repository` keeps its handle internal;
`withRepository` reaches it by reflection (a test fails if GitKit stops having
it). `clone` and `init` open their repository inside GitKit, so they see
`HOME` / `XDG_CONFIG_HOME` but not the `GIT_CONFIG_*` overrides yet.

`git config --show-origin` (with `--list` or a `--get`) prints
`file:<path>` / `command line:` and a tab before each entry.

### Process-global options and the embedder contract

libgit2's search paths and homedir are process-global. `Libgit2Sandboxing`
sets them for each run under one lock and, when the run ends (returning or
throwing), puts back the GLOBAL / XDG / SYSTEM search paths and the homedir it
found on entry (#288). Between runs libgit2 sees the process's own options, or
whatever the embedder set, never the last run's `HOME` or `GIT_CONFIG_GLOBAL`.

A libgit2 or GitKit call made outside a run while one is in progress, on
another thread, still sees that run's options. So with SwiftGit or GitLFSKit
linked, an embedder routes every libgit2 / GitKit call through an operation
(`GitClient`, or `GitLFSKit.withOperation`), which takes the same lock.

`--get <name> <value-pattern>` and `--unset <name> <value-pattern>` take
git's value pattern: a POSIX extended regular expression (the platform's
`regcomp`, as git's; `NSRegularExpression` on Windows), negated by a leading
`!`. A get shows the last value the pattern admits, a key without a value
reading as empty; an unset removes the one value it admits (a key without a
value only for a negated pattern), and is `warning: <name> has multiple
values` (status 5) when several would go. A pattern that doesn't compile is
`error: invalid pattern: <pattern>` (status 6), checked after the key and
before any config is read; a key git can't parse is its `error: key does not
contain a section: …` (status 1 for a get, 2 for an unset) or `error: invalid
key: …` (1). An unset, with or without a pattern, rewrites the file as git
does (`GitConfigFile`): the entry's line goes with the white space before it,
and a section left empty goes too unless a comment is next to it. The file is
locked as git locks it (`ConfigFileLock`): `<file>.lock` made exclusively by
the file a symlink points at, written, given the file's mode and renamed over
it; a lock another process holds is `could not lock config file <file>: File
exists` (status 255). The repository's own file is named `.git/config`.

Config files are read with git's own syntax rules, where libgit2's parser is
more lenient (an unterminated quote, a key starting with a digit or `-`, an
escape git doesn't know): what git refuses is `fatal: bad config line <n> in
file <path>` (status 128), for the scope's file, what it includes, and every
file a repository reads. A config path under a regular file is reported as
git reports it (`Not a directory`), to lock and to read.
