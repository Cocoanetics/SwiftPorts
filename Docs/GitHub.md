# GitHub port (`gh`)

Pure-Swift port of [`cli/cli`](https://github.com/cli/cli) (`gh`).
Targets a broad slice of the upstream surface — auth, repos, PRs,
issues, releases, projects (v2 GraphQL), workflows, runs, gists,
search, plus account-level admin.

## Targets

| Target / Product | Role |
|------------------|------|
| `GitHub` (lib)        | REST + GraphQL API client, OAuth device flow, Codable models, `RepositoryReference` parsing, `Configuration` + `ConfigurationResolver`, hosts.yml read/write. No ArgumentParser dependency. |
| `GhCommand` (lib)     | The whole AsyncParsableCommand subcommand tree. Importable across packages — SwiftBash extends `GhCommand` to register the entire `gh` surface as a Bash builtin. |
| `gh` (exec)           | Four-line `Entry.swift` wrapper. `@main` delegates to `GhCommand.main()`. |

Layout under `Sources/GitHub/{Lib,GhCommand,gh}/` per the SwiftPorts
umbrella convention (see [../AGENTS.md](../AGENTS.md)).

## Auth

```
gh auth login    [--web] [--clipboard]   OAuth device flow
gh auth status   [-h <host>] [--show-token]
gh auth logout   [-h <host>]
gh auth token    [-h <host>]             Print resolved token
```

`auth login --web` runs the device-code OAuth flow against
github.com (or `--hostname` for GitHub Enterprise). On approval, the
token lands in the macOS Keychain. `--clipboard` copies the user
code to the clipboard before opening the verification URL.

OAuth client-ID setup for the publish-time swap: see
[OAuthAppSetup.md](OAuthAppSetup.md).

Token resolution order, mirroring upstream:

1. `GH_TOKEN` env var
2. `GITHUB_TOKEN` env var
3. Keychain (`com.swiftgh.gh`, account = host)
4. `~/.config/gh/hosts.yml` `oauth_token` field (the upstream
   `--insecure-storage` fallback)
5. nil

Repo inference: `git remote get-url origin` via
`ForgeKit.ProcessGitClient`.

## Subcommand surface

```
gh repo       view / list / create / clone / fork / archive /
              edit / rename / delete
gh pr         list / view / create / edit / merge / close / reopen /
              ready / lock / checkout / checks / comment / diff /
              update-branch
gh issue      list / view / create / edit / close / reopen / lock /
              pin / develop / comment
gh release    list / view / create / edit / download / upload / delete
gh workflow   list / view / run / disable / enable
gh run        list / view (--jobs / --job / --log / --exit-status) /
              watch / rerun / cancel / download
gh project    list / view / create / edit / close / delete /
              copy / template / link / unlink /
              field-list / field-create / field-delete /
              item-list / item-add / item-archive / item-edit /
              item-create / item-delete
gh gist       list / view / create / delete
gh label      list / create / edit / delete / clone
gh search     code / commits / issues / repos / prs
gh org        list (more on the way)
gh ssh-key    list / add / delete
gh gpg-key    list / add / delete
gh variable   list / set / delete (repo + env scopes)
gh secret     list / set / delete (repo + env + dependabot scopes)
gh cache      list / delete
gh config     get / set / list
gh api        the generic raw-API hatch
gh attestation  verify / download / trusted-root  (alias `at`)
gh browse     open the resolved repo / PR / issue / file / commit
              in your browser (with `--no-browser` for printing only)
gh version
```

## Artifact attestations (`gh attestation`)

```
gh attestation verify <file|oci://image> (-R owner/repo | --owner owner)
    [--signer-workflow … | --signer-repo … | --cert-identity … | --cert-identity-regex …]
    [--cert-oidc-issuer …] [--predicate-type …] [--deny-self-hosted-runners]
    [--signer-digest …] [--source-ref …] [--source-digest …]
    [--bundle <file.json|file.jsonl> | --bundle-from-oci] [--custom-trusted-root <trusted_root.jsonl>]
    [--no-public-good] [-d sha256|sha512] [-L <limit>] [--hostname …]
    [--format json] [--jq …]
gh attestation download <file|oci://image> (-R owner/repo | --owner owner)
    [--predicate-type …] [-d sha256|sha512] [-L <limit>] [--hostname …]
gh attestation trusted-root [--tuf-url <url> --tuf-root <root.json>] [--verify-only]
```

Same flags, default policy, messages and exit codes as upstream gh
2.104.0: progress goes to stderr only when stdout is a terminal, failures
print `Error: …` and exit 1, `--format json` prints the same JSON array
(bundle re-serialized as protobuf JSON, `verificationResult` with the
certificate summary, verified timestamps, identity and in-toto statement),
and `download` writes `<alg>:<digest>.jsonl` (`<alg>-<digest>.jsonl` on
Windows) in the current directory.

**Container images.** Both `verify` and `download` resolve `oci://` subjects
from the registry's manifest bytes (including image indexes), using the image's
digest algorithm for digest-pinned references and SHA-256 for tags. The file
`--digest-alg` flag does not change this. By default bundles come from GitHub's
Attestations API; `verify --bundle-from-oci` instead reads Sigstore bundle
referrers, falling back to the OCI `sha256-<digest>` index tag when the registry
does not support the referrers API. `download` has no `--bundle-from-oci` flag,
matching upstream. Local `--bundle` files work with OCI subjects too, but the
image manifest must still be resolved against its registry.

Registry authentication uses Docker's `auths`, `credHelpers` and `credsStore`
configuration (`DOCKER_CONFIG` / `~/.docker/config.json`), or Podman's
`REGISTRY_AUTH_FILE` / XDG `containers/auth.json` fallback, with Basic and Bearer
token exchange. As in upstream gh 2.104.0's `authn.DefaultKeychain`, GitHub API
tokens (`GH_TOKEN` / `GITHUB_TOKEN`) are not registry credentials. Credential
helper processes are available on macOS and Linux; sandboxed Apple platforms
and Windows can use inline registry credentials. Bundle layers may be raw JSON
or gzip; desktop macOS, Linux and Windows also support zstd layers. The existing
`GzipKit` and `ZstdKit` targets supply decompression; no package dependencies
were added.

Verification runs in-process on [`SigstoreKit`](../Sources/SigstoreKit/),
the port of the sigstore-go v1.4.0 verifier gh uses, built on
swift-certificates, swift-asn1 and swift-crypto — no Go code, no `cosign`,
no shell-out:

- attestations by digest from `GET /repos/{owner}/{repo}/attestations/{digest}`
  (or `/orgs/{owner}/…`), each bundle read from its snappy-compressed
  `bundle_url`, from `--bundle`, or from OCI Sigstore bundle referrers;
- Sigstore bundles v0.1–v0.3 (gh itself requires v0.2+): the DSSE signature
  over the in-toto statement, checked with the leaf certificate's key;
- the Fulcio chain to the trusted root's CA for code signing, valid at every
  verified timestamp; the certificate's embedded SCTs (Public Good);
- Rekor v1 entries: signed entry timestamp, Merkle inclusion proof against
  the signed checkpoint, and the logged signature, certificate and payload
  hash matching the bundle; RFC 3161 timestamps from GitHub's TSA (private
  repositories, GitHub's Sigstore instance);
- the in-toto subject digest, the predicate type, and gh's certificate
  policy (source repository owner / URI, SAN pattern, OIDC issuer, runner
  environment, digests and ref).

**Trusted roots.** Without `--custom-trusted-root`, the Public Good and
GitHub trusted roots come from their TUF repositories
(`tuf-repo-cdn.sigstore.dev`, `tuf-repo.github.com`), starting from the same
`root.json` anchors upstream embeds (`Sources/SigstoreKit/TrustedRootData/`)
and cached for a day in gh's cache directory (`$XDG_CACHE_HOME/gh` or
`~/.cache/gh`, under `.sigstore/root`), as upstream does. As in sigstore-go
v1.4.0 and go-tuf v2.4.2, the cached metadata is verified from those embedded
anchors on every run, never from a cached `root.json`. Both anchors have
expired (Public Good v14 on 2026-06-22, GitHub v3 on 2025-04-11), so gh and
this port currently refresh online on every verification. Like upstream, the
port bundles no trusted root to fall back on: when TUF fails (the repository
can't be reached, or its metadata doesn't verify, rolls back or has
expired), that instance's verifier is left out, and verification fails when
neither is left. For offline verification, save the output of
`gh attestation trusted-root` (which always refreshes through TUF) and pass
it as `--custom-trusted-root`.

Not ported yet: GHE.com tenancy hosts (refused with an error),
`--template`, Rekor v2 (tile-based) log entries, and TTY-colorized JSON.

## Networking

- REST against `https://api.github.com` (or `https://<host>/api/v3`
  for GHES).
- GraphQL against `https://api.github.com/graphql`.
- Pagination follows the `Link: rel="next"` header (the GitHub
  convention, contrast with GitLab's `X-Next-Page`).
- Rate-limit headers (`X-RateLimit-Remaining`, `X-RateLimit-Reset`)
  are surfaced to callers; `gh api` shows them when verbose.
- 401 → `APIError.unauthenticated`, 404 → `.notFound`.
- Rate limits → `.rateLimited(resetAt:remaining:retryAfter:message:url:)`,
  classified like upstream's `isRateLimitError`: any 429 (GitHub uses it
  for both primary and secondary limits), 403 + remaining=0 (primary),
  or 403 + `Retry-After` (secondary). `retryAfter` carries the wait
  GitHub asked for so callers can honour it instead of guessing, parsed
  strictly as RFC 9110 `delay-seconds`; `message` keeps the server's
  text, which is what tells a secondary limit from a primary one.

## Embedded tools (no shellout)

Anything `gh` would otherwise spawn is handled in-process by a sibling
SwiftPorts library. Concretely:

| `gh` feature                                        | What upstream needs           | In-process via                                                                                  |
|-----------------------------------------------------|-------------------------------|-------------------------------------------------------------------------------------------------|
| `gh api --jq <filter>`                              | `jq` (embedded as gojq upstream) | [`JqKit`](../Sources/JqKit/)                                                                     |
| `gh api graphql -f query=...`                       | GraphQL `{query, variables, operationName}` envelope | Built into `ApiCommand` (no external tool)                                                      |
| `gh run view --log`                                 | reading entries out of a ZIP  | [`ZipKit`](../Sources/ZipKit/) (`ZipExtractor.printConcatenatedTextEntries`)                     |
| `gh run download`                                   | downloading workflow ZIP artifacts | `URLSession` + `ZipKit` for any in-process unpacking callers want                                |
| `gh release download --extract` for `.zip`           | `unzip`                       | [`ZipKit`](../Sources/ZipKit/)                                                                  |
| `gh release download --extract` for `.tar`           | `tar`                         | [`TarKit`](../Sources/TarKit/) (libarchive backend)                                              |
| `gh release download --extract` for `.tar.gz` / `.tgz` | `tar` + `gzip`             | `TarKit` (libarchive's gzip filter, available on every platform)                                  |
| `gh release download --extract` for `.tar.bz2`        | `tar` + `bzip2`              | `TarKit` (libarchive's bz2 filter, gated to macOS / Linux / Windows by libbz2 availability)      |
| `gh release download --extract` for `.tar.xz` / `.txz` | `tar` + `xz`               | `TarKit` directly on Linux / Windows; on Apple-mobile (no libarchive lzma) chained through [`XzKit`](../Sources/XzKit/) (Compression.framework backend) → `TarKit` |
| `gh release download --extract` for `.tar.zst`        | `tar` + `zstd`               | `TarKit` (libarchive's zstd filter, gated to macOS / Linux / Windows by libzstd availability)    |
| `gh release download --extract` for `.tar.lz4` / `.tlz4` | `tar` + `lz4`             | Always chained: [`Lz4Kit`](../Sources/Lz4Kit/) (Compression.framework on Apple, liblz4 on Linux / Windows) → `TarKit`. Libarchive's lz4 filter isn't compiled in, so this is the only path. |

The reason this matters: an iOS / sandboxed-macOS / server-side Swift
app embedding `GhCommand` can run **all** of the above without
spawning anything external. The same flag set, the same output, the
same exit codes — just no `Process`.

## Local git integration

`gh repo clone`, `gh pr checkout`, `gh pr create`, `gh issue develop`,
and `gh repo fork` go through `ForgeKit.GitClient`. By default
that's `ForgeKit.ProcessGitClient`, which shells out to the user's
`git` binary so their ssh-agent, credential helper, commit-signing
config, and hooks all keep working. Embedders that can't run `Process`
have two alternatives:

- Inject `ForgeKit.NoGitClient` — git-aware commands fail fast with a
  clear "this command needs git" message instead of crashing.
- Inject [`SwiftGit`](../Sources/SwiftGit/)'s `LibGit2GitClient` — a
  libgit2 1.9.x-backed in-process implementation that provides the
  same `GitClient` API. With this wired up, `gh repo clone` /
  `gh pr checkout` / `gh repo fork` run entirely in-process too.

## Adopts

- [`swift-argument-parser`](https://github.com/apple/swift-argument-parser)
- [`swift-http-types`](https://github.com/apple/swift-http-types)
- [`swift-configuration`](https://github.com/apple/swift-configuration)
  (with `YAML` + `CommandLineArguments` traits)
- [`swift-crypto`](https://github.com/apple/swift-crypto)
- [`swift-certificates`](https://github.com/apple/swift-certificates) and
  [`swift-asn1`](https://github.com/apple/swift-asn1) (through `SigstoreKit`,
  for `gh attestation`)
- [`Yams`](https://github.com/jpsim/Yams) for hosts.yml read/write
- Apple's `Security` framework for Keychain access
- Sibling SwiftPorts ports — see the embedded-tools table above.

## Skipped / out of scope

- **`gh codespace ssh`** — needs dev-tunnels and PTY plumbing.
- **`gh extension install`** — upstream extensions are Go binaries;
  the plugin model doesn't translate cleanly.
- **Web-OAuth flow** — device-code OAuth is sufficient.

## Testing

```bash
swift test --filter GitHubTests
```

`GitHubTests` covers SDK decode round-trips, OAuth device-flow
state machine, networking against a `URLProtocol` mock, hosts.yml
parsing, command argv parsing for the bigger commands, and a tiny
set of opt-in live API tests gated by `GH_TOKEN` env var.

Fixtures: `Tests/GitHubTests/Fixtures/` holds captured GitHub API
JSON responses used by the decode tests.
