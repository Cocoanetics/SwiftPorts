# iOS CI coverage audit (#344)

The single required `build-ios` job resolves the graph, compiles the complete
`SwiftPorts-Package` scheme with **unfiltered `build-for-testing` for
`generic/platform=iOS`**, then builds and executes the simulator target selection
in `Scripts/ci-ios-simulator.py`. Failure in either part fails the same job.
Signing is disabled only for the generic device compile. The simulator still
boots once, after compilation. No time limits, retries, or repository settings
change. There are no commands inside the device and no extra boot.

## Retained simulator coverage

The selection deliberately keeps whole test targets around platform-dependent
paths; it is broader than just suites with an explicit `os(iOS)` condition.

| Target(s) | Reason to retain on iOS |
| --- | --- |
| ZipKitTests, ForgeKitTests | Baseline archive, filesystem, secret-store and terminal coverage. `ForgeKit/IO/TTY.swift` explicitly returns false on iOS. |
| SwiftPortsTestSupportTests | Temporary-directory behavior in the test process's container. |
| TarKitTests | Archive/filesystem authorization and unavailable native compression filters on iOS. |
| XzKitTests, Lz4KitTests | Apple Compression instead of the Linux C-library paths. |
| GitHubTests | `ReleaseAssetExtractTests` exercises the explicit iOS plain-tar + XzKit fallback in `ReleaseDownload.swift`. `KeychainSecretStoreTests` covers Security.framework's app keychain, while ConfigFile, release upload/edit and OCI suites cover file and network authorization. The pre-existing real-Keychain opt-in (`SWIFTGH_KEYCHAIN_TESTS`) is unchanged: selection does not enable that skipped test. |
| SwiftGitTests, GitCommandTests | Shell sandbox/configuration and filesystem authorization; retain the surrounding target conservatively. Tests guarded to macOS/Linux still do not run on iOS. `GitClient+VerifySSH.swift` has an iOS unsupported-process branch; its current `GitClientVerifyTagTests` is desktop-only, so this change does not invent runtime coverage for it. |
| GitLFSKitTests | Sandbox/attribute authorization, streaming/filesystem filters, and `LFSVersion`'s Darwin path (`LFSEnvReportTests`). |
| GitLabTests | Generic-package filesystem/network authorization and streaming with Darwin Foundation. |
| SSHKitTests, SSHKeygenTests | `SSHClientSandboxTests`, identity and signature material, sandboxed file access. SSHKit itself has no Keychain backend. |
| FdTests | Embedded executable's sandbox-relative paths and terminal fallback behavior. |

Audit at main `af15f31cda296c120deda9f43c1174cd8ae99ebe`: searched Sources and
Tests for `os(iOS)`, `canImport(UIKit)`, Security/Keychain, sandbox and
file-protection APIs. No UIKit or file-protection-specific code was found.
The iOS guards found are TTY, LFSVersion, VerifySSH and release extraction;
their coverage/limitations are called out above. No suite restricted to iOS
or excluded from **both** macOS and Linux was found among the omitted targets.

## Suites omitted from simulator execution

Every name below belongs to the test target in its row. Both desktop jobs in
[the Swift workflow](../.github/workflows/swift.yml) build all tests, then run
unfiltered `swift test -v --skip-build --no-parallel` (Linux additionally uses
`--build-system native`). Neither job has a target/suite filter on that step.
The unfiltered steps include every suite compiled for their platform; the table
identifies suites excluded by platform guards. Existing runtime skips still apply. This is
a coverage-routing audit, not a claim that skipped tests executed. Entirely
desktop-only suites in these targets were already absent from the simulator.
All iOS-compilable targets below continue to compile in the device gate.

| Test target | Suites (Swift type names) | macOS coverage | Linux coverage |
| --- | --- | --- | --- |
| ZipTests | `ZipParsingTests` | Unfiltered package test step | Unfiltered package test step |
| UnzipTests | `UnzipParsingTests` | Unfiltered package test step | Unfiltered package test step |
| TarTests | `TarParsingTests` | Unfiltered package test step | Unfiltered package test step |
| GzipKitTests | `GzipKitSecurityTests`, `GzipKitTests`, `ZlibTests` | Unfiltered package test step | Unfiltered package test step |
| GzipTests | `GzipParsingTests` | Unfiltered package test step | Unfiltered package test step |
| Bzip2KitTests | `Bzip2KitTests` | Unfiltered package test step | Unfiltered package test step |
| Bzip2Tests | `Bzip2ParsingTests` | Unfiltered package test step | Unfiltered package test step |
| XzTests | `XzParsingTests` | Unfiltered package test step | Unfiltered package test step |
| ZstdKitTests | `ZstdKitTests` | Unfiltered package test step | Unfiltered package test step |
| ZstdKitTests | `ZstdLinkageTests` (macOS-only) | Unfiltered package test step | Not compiled (`#if os(macOS)`) |
| ZstdTests | `ZstdParsingTests` | Unfiltered package test step | Unfiltered package test step |
| Lz4Tests | `Lz4ParsingTests` | Unfiltered package test step | Unfiltered package test step |
| JqKitTests | `JqKitTests` | Unfiltered package test step | Unfiltered package test step |
| JqTests | `JqExecutableTests` | Unfiltered package test step | Unfiltered package test step |
| GlamKitTests | `RenderBodyTests`, `RendererTests`, `TableTests` | Unfiltered package test step | Unfiltered package test step |
| GlamTests | `GlamCommandTests` | Unfiltered package test step | Unfiltered package test step |
| SigstoreKitTests | `SigstoreBundleTests`, `SigstoreVerifierTests`, `TUFClientTests`, `TimestampAuthorityTests` | Unfiltered package test step | Unfiltered package test step |
| GitLFSTestSupportTests | `LFSTestServerTests`, `LFSWireClientTests`, `LFSHeldObjectRequestTests` | Unfiltered package test step | Unfiltered package test step |
| RipgrepKitTests | `GitignoreGlobTests`, `IgnoreSetTests`, `PatternMatcherTests`, `SearcherTests`, `TypeRegistryTests`, `WalkerTests` | Unfiltered package test step | Unfiltered package test step |
| RgTests | `RgExecutableTests` | Unfiltered package test step | Unfiltered package test step |
| FdKitTests | `FdEngineTests`, `LsColorsTests`, `PatternMatcherTests` | Unfiltered package test step | Unfiltered package test step |
| SSHTestSupportTests | `ThrowawaySSHDTests` | Unfiltered package test step | Unfiltered package test step |
| SSHTests | `SSHArgumentsParserTests`, `SSHExecutableSuppliedIdentityTests`, `SSHExecutableTests` | Unfiltered package test step | Unfiltered package test step |
| GitKitSSHTests | `GitKitSSHBridgeThreadingTests`, `GitKitSSHCancellationTests`, `GitKitSSHEndToEndTests`, `GitKitSSHTransportProviderQuotingTests` | Unfiltered package test step | Unfiltered package test step |
| Sqlite3Tests | `Sqlite3ExecutableTests` | Unfiltered package test step | Unfiltered package test step |

## Hosted verification still required

Telemetry is retained on successful and failed runs. Compare samples after
`simctl boot` with the previously observed load **300–600**, including swap and
the busiest simulator processes. Local tests cannot establish the hosted
runner's load or reliability. Keep #344 open until **ten consecutive
first-attempt iOS passes** have been demonstrated; a passing retry does not count.
