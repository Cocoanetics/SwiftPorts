// swift-tools-version:6.2
import PackageDescription
#if os(Windows) || os(Linux)
import Foundation
#endif

// Platforms where ArgumentParser-bearing command targets may enter a
// TEST target's module graph. Excludes Android: its explicit-module
// dependency scanner trips a spurious 'Android' <-> 'ArgumentParser'
// cycle once the large `--build-tests` graph pulls ArgumentParser into a
// test target. The argv-parsing test targets drop their `*Command`
// dependency on Android via this list; their sources carry a matching
// `#if !os(Android)` so nothing references the absent module there.
let commandTestPlatforms: [Platform] = [
    .macOS, .iOS, .tvOS, .watchOS, .linux, .windows,
]

// `swift build` is invoked with TARGET_OS_ANDROID=1 by
// skiptools/swift-android-action when cross-compiling for Android. The
// ArgumentParser command/executable layer (the `*Command` libraries,
// their executables, and the argv-parsing test targets) can't share
// Android's large `--build-tests` module-scanner graph — it trips a
// spurious 'Android' <-> 'ArgumentParser' explicit-module cycle (an
// upstream toolchain bug). The realistic Android consumer is SwiftBash
// embedding the SDK *libraries*, which — after the ArgumentParser
// decouple (ForgeKit + ShellKit) — build and test cleanly. So drop that
// command layer from Android builds; the SDK libraries and their
// ArgumentParser-free test suites stay and run on the emulator.
let buildingForAndroid = Context.environment["TARGET_OS_ANDROID"] == "1"

let androidDroppedTargets: Set<String> = [
    // command (ArgumentParser) libraries
    "ZipCommand", "UnzipCommand", "TarCommand", "GzipCommand",
    "Bzip2Command", "XzCommand", "ZstdCommand", "Lz4Command",
    "JqCommand", "GlamCommand", "GhCommand", "GlabCommand",
    "GitCommand", "RgCommand", "FdCommand", "Sqlite3Command", "SSHCommand", "SSHKeygenCommand",
    "ssh-keygen", "SSHKeygenTests",
    "SwiftPortsCommands",
    // executables
    "zip", "unzip", "tar", "gzip", "gunzip", "zcat", "bzip2", "bunzip2",
    "bzcat", "xz", "unxz", "xzcat", "zstd", "unzstd", "zstdcat", "lz4",
    "unlz4", "lz4cat", "jq", "glam", "gh", "glab", "git", "rg", "fd",
    "sqlite3", "ssh",
    // argv-parsing test targets (each needs a `*Command` lib)
    // NB: there's no Sqlite3 test target here — the `Sqlite3Shell` driver and
    // its suite live in Cocoanetics/SQLiteKit now, which exercises them on
    // every platform itself.
    "ZipTests", "UnzipTests", "TarTests", "GzipTests", "Bzip2Tests",
    "XzTests", "ZstdTests", "Lz4Tests", "JqTests", "GlamTests",
    "GitCommandTests", "RgTests", "FdTests", "SSHTests",
    // GitHubTests, SSHKitTests and GitKitSSHTests all link a C++ SwiftPM
    // target (swift-crypto's BoringSSL, via GitHub / SSHKit's shared
    // `Crypto` product — GitKitSSHTests pulls it in transitively through
    // SSHKit). Linking C++ into the xctest executable makes swiftc go
    // through clang's C++ link driver, which injects host C++ defaults
    // (-lstdc++ + a host /usr/lib/x86_64-linux-gnu search path) and
    // breaks Bionic libc resolution for the whole bundle. Dropping them
    // keeps the test bundle C++-free so the other SDK suites link + run
    // on the emulator. (All three still run on the four full-build
    // platforms; `SSHKit`/`GitKitSSH` themselves — the libraries, not
    // their tests — stay on Android, same as `GitHub`.)
    "GitHubTests", "SSHKitTests", "GitKitSSHTests",
    // SigstoreKitTests links the same BoringSSL C++ target through
    // SigstoreKit's `Crypto` / `X509` dependencies; `SigstoreKit` stays.
    "SigstoreKitTests",
    // GitLFSKitTests links swift-crypto's BoringSSL C++ target too (through
    // GitLFSKit's `Crypto` dependency), so it's dropped for the same reason.
    // `GitLFSKit` itself stays on Android.
    // GitLFSTestSupport is the in-process LFS server (NIOHTTP1, issue #199):
    // a library product for test targets only. It links swift-crypto so
    // verify can check the object id. GitLFSTestSupportTests links that
    // server too. Both are dropped with GitLFSKitTests.
    "GitLFSKitTests",
    "GitLFSTestSupport",
    "GitLFSTestSupportTests",
    // SSHTestSupport is the throwaway `sshd` fixture (issue #292): a library
    // product for test targets only, dropped with the SSH test targets that use it.
    "SSHTestSupport",
    "SSHTestSupportTests",
]

func androidFiltered(products list: [Product]) -> [Product] {
    buildingForAndroid
        ? list.filter { !androidDroppedTargets.contains($0.name) }
        : list
}
// `extraHostGated` carries the host-gated system-library shims (issue #80).
// They're passed as a separate parameter — rather than concatenated onto the
// big `targets:` literal with `+` at the call site — so that ~90-element
// literal stays a *direct* argument the type-checker checks top-down against
// `[Target]`. Wrapping such a literal in a `+` expression instead forces
// expensive bidirectional overload inference across the whole thing and makes
// Xcode's manifest compiler time out ("unable to type-check this expression in
// reasonable time"). Here `+` only ever joins the two small shim arrays.
func androidFiltered(targets list: [Target], plus extraHostGated: [Target] = []) -> [Target] {
    let all = list + extraHostGated
    return buildingForAndroid
        ? all.filter { !androidDroppedTargets.contains($0.name) }
        : all
}

// MARK: Host-gated system-library shims (issue #80)
//
// A `systemLibrary` target with a `pkgConfig:` is probed by SwiftPM/Xcode
// during package resolution on *every* host — `.when(platforms:)` only
// conditions the build-graph *edge* that consumes it, not the declaration
// itself. So a Linux/Windows-only system library that is merely *declared*
// off-host still gets `pkg-config`'d on macOS, and a failed probe prints a
// spurious provider hint (`brew install …`) on every build (surfaced via the
// iBash app in Xcode).
//
// Gate such declarations on the host with `#if`, which is evaluated against
// the machine running the manifest: off-host the target doesn't exist, so
// nothing is probed. Each consuming edge keeps its `.when(platforms:)`
// condition — that's what still prunes the library for the *Android*
// destination cross-built from a Linux host, the one case `#if os(Linux)`
// can't see. The only scenario host-gating gives up is cross-compiling *for*
// Linux/Windows *from* macOS — which couldn't link the system library from a
// Mac host anyway.
//
// libsecret is Linux-only (Apple → Keychain, Windows → Credential Manager);
// liblzma / liblz4 are Linux+Windows (Apple → Compression.framework); libzstd
// is Linux+Windows too (macOS → facebook/zstd compiled from source, issue
// #320, so no Homebrew dylib is linked). bzip2 is *not* gated — CBzip2 has no
// `pkgConfig:` and links the macOS SDK's libbz2, so nothing is probed.
#if os(Linux)
// libsecret's GIO metadata pulls in GModule's -pthread flags, rejected by
// SwiftPM. For standard /usr installs, use only the headers and direct link
// dependencies CSecretShim needs. Preserve installed metadata for custom
// prefixes/search paths and paths SwiftPM cannot parse (it splits on spaces).
let libsecretPkgConfig: String = {
    let installed = "libsecret-1"
    let metadata = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .appendingPathComponent("Sources/CLibSecret/swiftports-libsecret.pc").path
    guard !metadata.contains(where: { $0.isWhitespace }),
          ["PKG_CONFIG_PATH", "PKG_CONFIG_LIBDIR", "PKG_CONFIG_SYSROOT_DIR"].allSatisfy({
              Context.environment[$0]?.isEmpty != false
          }) else { return installed }

    let query = Process()
    query.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    query.arguments = ["pkg-config", "--variable=prefix", installed]
    let output = Pipe()
    query.standardOutput = output
    query.standardError = FileHandle.nullDevice
    do {
        try query.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        query.waitUntilExit()
        guard query.terminationStatus == 0,
              String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) == "/usr"
        else { return installed }
        return metadata
    } catch {
        return installed
    }
}()

let secretTargets: [Target] = [
    // CLibSecret exposes the system libsecret headers (pkg-config
    // `libsecret-1`); CSecretShim wraps its C-variadic password API in
    // fixed-arity functions that ForgeKit's `LibSecretStore` calls.
    .systemLibrary(
        name: "CLibSecret",
        path: "Sources/CLibSecret",
        pkgConfig: libsecretPkgConfig,
        providers: [
            .apt(["libsecret-1-dev"]),
            .brew(["libsecret"]),
        ]
    ),
    .target(
        name: "CSecretShim",
        dependencies: ["CLibSecret"],
        path: "Sources/CSecretShim",
        publicHeadersPath: "include"
    ),
]
let forgeKitSecretDependencies: [Target.Dependency] = [
    .target(name: "CSecretShim", condition: .when(platforms: [.linux])),
]
#else
let secretTargets: [Target] = []
let forgeKitSecretDependencies: [Target.Dependency] = []
#endif

#if os(Linux) || os(Windows)
let compressionShimTargets: [Target] = [
    .systemLibrary(
        name: "CLZMA",
        path: "Sources/CLZMA",
        pkgConfig: "liblzma",
        providers: [
            .brew(["xz"]),
            .apt(["liblzma-dev"]),
        ]
    ),
    .systemLibrary(
        name: "CLz4",
        path: "Sources/CLz4",
        pkgConfig: "liblz4",
        providers: [
            .brew(["lz4"]),
            .apt(["liblz4-dev"]),
        ]
    ),
    .systemLibrary(
        name: "CZstd",
        path: "Sources/CZstd",
        pkgConfig: "libzstd",
        providers: [
            .apt(["libzstd-dev"]),
        ]
    ),
]
let xzKitShimDependencies: [Target.Dependency] = [
    .target(name: "CLZMA", condition: .when(platforms: [.linux, .windows])),
]
let lz4KitShimDependencies: [Target.Dependency] = [
    .target(name: "CLz4", condition: .when(platforms: [.linux, .windows])),
]
let zstdKitShimDependencies: [Target.Dependency] = [
    .target(name: "CZstd", condition: .when(platforms: [.linux, .windows])),
]
#else
let compressionShimTargets: [Target] = []
let xzKitShimDependencies: [Target.Dependency] = []
let lz4KitShimDependencies: [Target.Dependency] = []
let zstdKitShimDependencies: [Target.Dependency] = []
#endif

// Only Windows compiles the temporary FoundationNetworking #5532 workaround.
// Use the SDK's static Schannel curl, not a separately installed DLL or curl.
#if os(Windows)
#if arch(arm64)
let lfsCurlArchitecture = "aarch64"
#else
let lfsCurlArchitecture = "x86_64"
#endif
let lfsCurlSDK = Context.environment["SDKROOT"] ?? ""
let lfsCurlSDKURL = URL(fileURLWithPath: lfsCurlSDK)
let lfsCurlDirectories = [
    lfsCurlSDKURL.appendingPathComponent("usr/lib/swift_static/windows/\(lfsCurlArchitecture)"),
    lfsCurlSDKURL.deletingLastPathComponent().appendingPathComponent(
        "WindowsExperimental.sdk/usr/lib/swift_static/windows/\(lfsCurlArchitecture)"),
    lfsCurlSDKURL.appendingPathComponent("usr/lib/swift/windows/\(lfsCurlArchitecture)")
]
guard let lfsCurlDirectory = lfsCurlDirectories.first(where: {
    FileManager.default.fileExists(atPath: $0.appendingPathComponent("libcurl.lib").path)
}) else {
    fatalError("The Swift Windows SDK (SDKROOT) must include static libcurl.lib for the #5532 workaround")
}
let lfsUploadTargets: [Target] = [
    .target(
        name: "CLFSCurl",
        path: "Sources/GitLFSKit/CLFSCurl",
        publicHeadersPath: "include",
        // Absolute -l operands select only these SDK archives without adding
        // the static Swift runtime directory to the general library search.
        linkerSettings: ["libcurl", "zlibstatic", "brotlidec", "brotlicommon"].map {
            .linkedLibrary(lfsCurlDirectory.appendingPathComponent($0).path)
        } + [
            .linkedLibrary("ws2_32"), .linkedLibrary("crypt32"),
            .linkedLibrary("secur32"), .linkedLibrary("normaliz"),
            .linkedLibrary("bcrypt"), .linkedLibrary("advapi32")
        ]
    )
]
let lfsUploadDependencies: [Target.Dependency] = [.target(name: "CLFSCurl", condition: .when(platforms: [.windows]))]
#else
let lfsUploadTargets: [Target] = []
let lfsUploadDependencies: [Target.Dependency] = []
#endif

// SwiftPorts is a monorepo of pure-Swift, cross-platform
// reimplementations of standard CLI tools and SDK clients.
//
// Layout convention:
//   - A pure library port lives flat at `Sources/<Name>/`.
//   - A library + binary(ies) port lives under an umbrella folder
//     `Sources/<Umbrella>/` with these subfolders:
//       Lib/             — the SDK library target, named "<Umbrella>"
//       <X>Command/      — one library target per binary, holds the
//                          AsyncParsableCommand types (extendable by
//                          SwiftBash via cross-package import)
//       <x>/             — one executable target per binary, a four-line
//                          @main wrapper that delegates to <X>Command
//   - Library target names are PascalCase, executable target names are
//     lowercase and match the binary name.

let package = Package(
    name: "SwiftPorts",
    // Platforms aligned with our largest direct Apple dependency,
    // swift-archive (`.macOS(.v13), .iOS(.v15), .tvOS(.v15), .watchOS(.v10)`),
    // and with downstream SwiftBash. Sites that legitimately need
    // newer-OS API (`Synchronization.Mutex`,
    // `swift-configuration`'s `ConfigReader`) gate locally with
    // `@available` instead of forcing the package floor up.
    platforms: [
        .macOS(.v13),
        .iOS(.v16),
        .tvOS(.v16),
        .watchOS(.v9),
    ],
    products: androidFiltered(products: [
        // ForgeKit — host-agnostic CLI plumbing (IO, Git, Secrets).
        // The previous `Sandbox` product moved upstream to
        // [ShellKit](https://github.com/Cocoanetics/ShellKit) — every
        // library that virtualises URLs / env / argv now depends on
        // ShellKit and reads through `Shell.current`.
        .library(name: "ForgeKit", targets: ["ForgeKit"]),

        // ZipKit umbrella — Info-ZIP family.
        .library(name: "ZipKit", targets: ["ZipKit"]),
        .library(name: "ZipCommand", targets: ["ZipCommand"]),
        .library(name: "UnzipCommand", targets: ["UnzipCommand"]),
        .executable(name: "zip", targets: ["zip"]),
        .executable(name: "unzip", targets: ["unzip"]),

        // TarKit umbrella — POSIX tar with libarchive backend.
        .library(name: "TarKit", targets: ["TarKit"]),
        .library(name: "TarCommand", targets: ["TarCommand"]),
        .executable(name: "tar", targets: ["tar"]),

        // GzipKit umbrella — single-file gzip via libarchive's
        // raw + gzip filter. One library + three personalities
        // (gzip / gunzip / zcat).
        .library(name: "GzipKit", targets: ["GzipKit"]),
        .library(name: "GzipCommand", targets: ["GzipCommand"]),
        .executable(name: "gzip", targets: ["gzip"]),
        .executable(name: "gunzip", targets: ["gunzip"]),
        .executable(name: "zcat", targets: ["zcat"]),

        // Bzip2Kit umbrella — single-file bzip2 via libbz2's stream API.
        .library(name: "Bzip2Kit", targets: ["Bzip2Kit"]),
        .library(name: "Bzip2Command", targets: ["Bzip2Command"]),
        .executable(name: "bzip2", targets: ["bzip2"]),
        .executable(name: "bunzip2", targets: ["bunzip2"]),
        .executable(name: "bzcat", targets: ["bzcat"]),

        // XzKit umbrella — single-file xz / lzma2 via liblzma's stream API.
        .library(name: "XzKit", targets: ["XzKit"]),
        .library(name: "XzCommand", targets: ["XzCommand"]),
        .executable(name: "xz", targets: ["xz"]),
        .executable(name: "unxz", targets: ["unxz"]),
        .executable(name: "xzcat", targets: ["xzcat"]),

        // ZstdKit umbrella — single-file Zstandard via libzstd's stream API.
        .library(name: "ZstdKit", targets: ["ZstdKit"]),
        .library(name: "ZstdCommand", targets: ["ZstdCommand"]),
        .executable(name: "zstd", targets: ["zstd"]),
        .executable(name: "unzstd", targets: ["unzstd"]),
        .executable(name: "zstdcat", targets: ["zstdcat"]),

        // Lz4Kit umbrella — single-file LZ4 frame format. Apple
        // platforms back the engine with Compression.framework's
        // LZ4_RAW; Linux/Windows use system liblz4.
        .library(name: "Lz4Kit", targets: ["Lz4Kit"]),
        .library(name: "Lz4Command", targets: ["Lz4Command"]),
        .executable(name: "lz4", targets: ["lz4"]),
        .executable(name: "unlz4", targets: ["unlz4"]),
        .executable(name: "lz4cat", targets: ["lz4cat"]),

        // JqKit umbrella — pure-Swift jq engine. No system C dependency,
        // so the library and command targets work everywhere; the `jq`
        // executable target is universal too (Apple-mobile builds it as
        // a stub that's never invoked).
        .library(name: "JqKit", targets: ["JqKit"]),
        .library(name: "JqCommand", targets: ["JqCommand"]),
        .executable(name: "jq", targets: ["jq"]),

        // SQLiteKit umbrella — the `sqlite3` shell port. The SDK (vendored
        // amalgamation + Swift glue) lives in Cocoanetics/SQLiteKit; this repo
        // owns the shell port and both CLI faces on top of it. The `sqlite3`
        // executable is the valuable artifact on macOS / Linux (Apple-mobile
        // builds it as a never-invoked stub, like the rest of our CLIs).
        //
        //   • Sqlite3Shell  — the argv parser / dot-command / REPL driver
        //                     (`Sqlite3Executable`) plus its ShellKit-`Command`
        //                     face (`Sqlite3Builtin`). ArgumentParser-free, so
        //                     it builds on every platform (Android included); a
        //                     host shell installs the builtin as a virtual bin.
        //   • Sqlite3Command — the thin `Sqlite3: AsyncParsableCommand` wrapper
        //                     (the macOS-CLI face; the only
        //                     ArgumentParser-bearing layer, dropped on Android
        //                     with the rest of the command set).
        .library(name: "Sqlite3Shell", targets: ["Sqlite3Shell"]),
        .library(name: "Sqlite3Command", targets: ["Sqlite3Command"]),
        .executable(name: "sqlite3", targets: ["sqlite3"]),

        // SwiftPortsCommands — every ArgumentParser-backed port vended as a
        // ready-to-install ShellKit `Command` (bridged via ShellKit's
        // `ShellCommandKit`). A host shell (e.g. SwiftBash) installs these as
        // virtual bins without bridging anything itself. ArgumentParser-bearing
        // ⇒ dropped on Android; the ArgumentParser-free `sqlite3` builtin
        // (`Sqlite3Shell` product) is the exception that survives there.
        .library(name: "SwiftPortsCommands", targets: ["SwiftPortsCommands"]),

        // GlamKit umbrella — Glamour-compatible Markdown→ANSI renderer.
        // Pure-Swift port of charmbracelet/glamour built on apple/swift-
        // markdown. Honors `GLAMOUR_STYLE`, terminal capability (TERM /
        // COLORTERM / NO_COLOR), and emits OSC 8 hyperlinks when the
        // terminal supports them. Used by GitHub / GitLab umbrellas to
        // render PR/issue/release bodies and comments.
        .library(name: "GlamKit", targets: ["GlamKit"]),
        .library(name: "GlamCommand", targets: ["GlamCommand"]),
        .executable(name: "glam", targets: ["glam"]),

        // SigstoreKit — the sigstore-go verification subset `gh attestation`
        // uses (bundles, trusted roots, TUF, Fulcio/Rekor/CT/RFC 3161 checks).
        .library(name: "SigstoreKit", targets: ["SigstoreKit"]),

        // GitHub umbrella — gh(1) port.
        .library(name: "GitHub", targets: ["GitHub"]),
        .library(name: "GhCommand", targets: ["GhCommand"]),
        .executable(name: "gh", targets: ["gh"]),

        // GitLab umbrella — glab port.
        .library(name: "GitLab", targets: ["GitLab"]),
        .library(name: "GlabCommand", targets: ["GlabCommand"]),
        .executable(name: "glab", targets: ["glab"]),

        // SwiftGit umbrella — libgit2-backed `GitClient` SDK + `git` CLI.
        // SDK lib is named `SwiftGit` (matching the umbrella folder) so
        // its `SwiftGit.build` artifact directory doesn't case-fold-collide
        // with `git.build` on macOS's case-insensitive filesystem.
        .library(name: "SwiftGit", targets: ["SwiftGit"]),
        .library(name: "GitCommand", targets: ["GitCommand"]),
        .executable(name: "git", targets: ["git"]),

        // RipgrepKit umbrella — pure-Swift port of BurntSushi/ripgrep.
        // Engine respects `.gitignore` / `.ignore` / `.rgignore`, has a
        // `--type` registry mirroring upstream's defaults, supports
        // multi-line / fixed-string / smart-case modes, and emits JSON
        // Lines output compatible with `rg --json` consumers (Pi's grep
        // tool, ripgrep editor plugins, etc.).
        .library(name: "RipgrepKit", targets: ["RipgrepKit"]),
        .library(name: "RgCommand", targets: ["RgCommand"]),
        .executable(name: "rg", targets: ["rg"]),

        // FdKit umbrella — pure-Swift port of sharkdp/fd. Reuses
        // RipgrepKit's gitignore-aware Walker for traversal; layers
        // an fd-flavored pattern matcher (regex / glob / fixed
        // strings, basename- or full-path-matched), type / size /
        // time filters, and a printer over it. Respects `.gitignore`,
        // `.ignore`, `.fdignore`, the user's global git ignore, and
        // parent-directory ignore files just like upstream fd.
        .library(name: "FdKit", targets: ["FdKit"]),
        .library(name: "FdCommand", targets: ["FdCommand"]),
        .executable(name: "fd", targets: ["fd"]),

        // SSHKit — in-process, OpenSSH-compatible SSH client engine and
        // non-interactive ssh(1) command on mainline apple/swift-nio-ssh.
        .library(name: "SSHKit", targets: ["SSHKit"]),
        .library(name: "SSHCommand", targets: ["SSHCommand"]),
        .library(name: "SSHKeygenCommand", targets: ["SSHKeygenCommand"]),
        .executable(name: "ssh-keygen", targets: ["ssh-keygen"]),
        .executable(name: "ssh", targets: ["ssh"]),

        // GitKitSSH — in-process SSH transport for GitKit over SSHKit
        // (issue #113), implementing GitKit 2.2.0's
        // `GitSSHTransportProvider` hook. Opt-in: a host calls
        // `GitKitSSH.install()` itself; `SwiftGit`/`GitCommand` never do.
        .library(name: "GitKitSSH", targets: ["GitKitSSH"]),

        // GitLFSKit — Git LFS SDK (git-lfs ≥ 3.x port, issue #184): v1
        // pointers and the local object store shared by linked worktrees.
        .library(name: "GitLFSKit", targets: ["GitLFSKit"]),
        // In-process LFS server for downstream test targets (excluded on Android).
        .library(name: "GitLFSTestSupport", targets: ["GitLFSTestSupport"]),
        // Throwaway `sshd` fixture for downstream test targets (excluded on Android).
        .library(name: "SSHTestSupport", targets: ["SSHTestSupport"]),
    ]),
    // Package traits — opt-in, build-time toggles. Off by default (none are
    // listed in any `.default(enabledTraits:)`).
    //
    // FTS5 and SQLiteVec forward to the external Cocoanetics/SQLiteKit
    // package's same-named traits, which compile the engine with
    // -DSQLITE_ENABLE_FTS5 and link in the vendored sqlite-vec amalgamation
    // (`vec0` vector / semantic search) respectively.
    //   • depending on this package:   .package(url: …, traits: ["FTS5", "SQLiteVec"])
    //   • building this package direct: swift build --traits FTS5,SQLiteVec
    traits: [
        .trait(name: "FTS5",
               description: "Compile SQLite with FTS5 full-text search."),
        .trait(name: "SQLiteVec",
               description: "Compile in sqlite-vec for on-device vector / semantic search."),
    ],
    dependencies: [
        // Apple / swiftlang
        .package(url: "https://github.com/apple/swift-argument-parser",
                 from: "1.3.0"),
        .package(url: "https://github.com/apple/swift-log",
                 from: "1.5.0"),
        .package(url: "https://github.com/apple/swift-http-types",
                 from: "1.3.0"),
        .package(url: "https://github.com/apple/swift-configuration",
                 from: "1.2.0",
                 traits: [.defaults, "YAML", "CommandLineArguments"]),
        .package(url: "https://github.com/apple/swift-crypto",
                 from: "3.0.0"),
        // X.509 parsing, chain validation and ASN.1 for SigstoreKit
        // (`gh attestation`, issue #341). 1.21.2 is the newest release
        // that still accepts swift-crypto 3.x and has the raw-signature
        // `Certificate.PublicKey.isValidSignature(_:for:signatureAlgorithm:)`.
        .package(url: "https://github.com/apple/swift-certificates",
                 from: "1.21.2"),
        .package(url: "https://github.com/apple/swift-asn1",
                 from: "1.1.0"),

        // Engine for SSHKit: mainline SwiftNIO SSH (Citadel and its
        // swift-nio-ssh fork are reference-only, per issue #112 — no
        // dependency, no fork). Pre-1.0, so pinned the way ShellKit /
        // SQLiteKit are: `.upToNextMinor`. swift-nio itself is declared
        // directly too — SwiftPM requires every `.product(package:)`
        // reference to name a package this manifest depends on directly,
        // even when (as here) it's also a transitive dependency of
        // swift-nio-ssh.
        .package(url: "https://github.com/apple/swift-nio",
                 from: "2.81.0"),
        .package(url: "https://github.com/apple/swift-nio-ssh",
                 .upToNextMinor(from: "0.15.0")),

        // Community
        .package(url: "https://github.com/jpsim/Yams",
                 from: "6.0.0"),
        // libarchive-backed multi-format archive library (tar, zip, 7z,
        // cpio, xar, ISO9660, …) with gzip/bzip2/xz/zstd filters — backs
        // the tar/zip CLI ports. 3.8.9 is the first upstream tag carrying
        // the platform-narrowed gating from marcprux/swift-archive#2.
        // GitKit's `Archive` trait requires the same `from: "3.8.9"` (the
        // dependency graph must agree on one version of the package).
        .package(url: "https://github.com/marcprux/swift-archive",
                 from: "3.8.9",
                 traits: [.defaults,
                          "GzipSupport",
                          "Bzip2Support",
                          "LZMASupport",
                          "ZstdSupport"]),
        // Zstandard compiled from source — backs ZstdKit on macOS so it is
        // built for the package deployment target instead of linking
        // Homebrew's libzstd (issue #320). swift-archive is to move to the
        // same package (#321) so the graph carries exactly one zstd.
        .package(url: "https://github.com/facebook/zstd",
                 from: "1.5.7"),

        // Cocoanetics/GitKit: the libgit2 C library (pristine submodule,
        // curated Windows-safe `CGitKit` module) plus the typed Swift SDK
        // (`Repository` + operations) SwiftGit's GitClient composes. GitKit
        // versions independently of libgit2 (2.x vendors libgit2 v1.9.4).
        // The `Archive` trait turns on `Repository.archive` (libarchive via
        // the swift-archive above), backing our `git archive` subcommand.
        // GitKit 2.1.0 is the first release that requires swift-archive by
        // version, which is what lets us enable the trait from a version
        // requirement here (a stable-version package may not activate an
        // unstable-version dependency). GitKit 2.2.0 adds GitSSHTransport,
        // the hook GitKitSSH (issue #113) implements over SSHKit. GitKit 2.3.0
        // takes remotes as strings and fetches from / pushes to a URL or
        // path, which `git clone`, `remote add|set-url`, `fetch` and `push`
        // rely on. GitKit 2.4.0 fetches and pushes a set of refspecs at
        // once (negative, pattern and matching refspecs), which `git fetch`
        // and `git push` need to apply them as git does. GitKit 2.5.0
        // pushes what git's rules allow and reports the rest as
        // `PushRejectedError`, which `git push` turns into git's verdict.
        // GitKit 2.6.0 connects fetch and push at a location the caller
        // resolved, showing the remote as configured or typed, so a
        // relative remote opens from the top of the work tree, as in git,
        // and the gate authorizes exactly where libgit2 connects.
        // GitKit 2.7.0 adds per-ref force-with-lease (`PushLeases`) and
        // which tags a fetch brings (`FetchTags`), which `git push
        // --force-with-lease` and `git fetch --tags`/`--no-tags` need.
        // GitKit 2.8.0's octopus merge (`octopusMerge`,
        // `mergeHeads(reducing:)`, `mergeName`) is what
        // `git merge <a> <b>…` and an octopus `git pull` run on. GitKit 2.9.0's
        // `ConfigIncludePolicy` lets the sandbox authorise each `[include]`
        // file libgit2 opens, and set/unset look at the file written only.
        // GitKit 2.10.0 signs commits and tags through a per-repository
        // `GitSigner` with an explicit `SignMode`, and reads signatures
        // back (`commitSignatures`, `tagSignature`) for verify-commit and
        // `log --show-signature`.
        // GitKit 2.10.1 honours merge/rebase signature environments and
        // writes mergetag headers when merging annotated tags.
        // 2026-11-20: 2.12.0 adds the streaming GitFilters contract for
        // opt-in, in-process LFS filters and callback repository metadata.
        // 2.12.1 hides dynamic OpenSSL pointers to prevent Linux TLS symbol collisions.
        // 2.13.0's `push(…, beforeSending:)` hands over the updates git
        // gives its pre-push hook, which `git push` uploads LFS objects for.
        // 2.14.0 adds typed repository config-level APIs and creation-time
        // repository preparation callbacks for clone/worktree bootstrap (#89, #90).
        // 2.16.0's `Repository.withOperationConfiguration` gives an operation's
        // config levels to the submodule handles libgit2 opens itself (#98).
        // 2.17.0 rolls back clone/worktree initialization when an include is
        // refused before repository preparation, preserving existing files (#101).
        // 2.18.0's typed `ConfigLayer`s (`addConfigLayers`, `OperationConfiguration.layers`)
        // keep command-line include files in their place without a raw write target (#108).
        // 2.19.0 moves command-line layers to `OperationConfiguration(levels:layers:)`
        // (#111). 2.20.0's `CommandLineConfig` evaluates `-c includeIf.*`
        // per handle (gitdir, onbranch, hasconfig) and reports git's
        // relative-condition diagnostic (#287); 2.20.1 reads the config of
        // the path-less repository `git clone` resolves its URL in.
        // 2.24.0 reports a file that was moved and edited as `.renamed`
        // with its old path (#156), which `git reset` needs to list the
        // old path as deleted.
        .package(url: "https://github.com/Cocoanetics/GitKit",
                 from: "2.24.0",
                 traits: [.defaults, "Archive"]),

        // ShellKit owns the virtualised shell-environment surface
        // (IO sinks, Environment, Sandbox URL gate, NetworkConfig,
        // ProcessTable, HostInfo, BinCatalog, the Command protocol,
        // ParsableCommand bridge). SwiftPorts CLIs read/write through
        // `Shell.current` so they participate in any host's pipeline
        // (SwiftBash, swift-js, SwiftScript, …) without a fork.
        // ShellKit carries zero ArgumentParser dependency — the
        // ParsableCommand bridge lives in the separate `ShellCommandKit`
        // product — which keeps ArgumentParser off every SDK library's
        // module graph (see Docs/Android.md).
        //
        // Versioned so SwiftPorts itself can be required by version (SwiftPM
        // refuses a version requirement on a package whose dependencies are
        // branch-pinned). `upToNextMinor` because ShellKit is 0.x and a minor
        // bump may change API; the family moves minors together
        // (Cocoanetics/SwiftBash#89).
        .package(url: "https://github.com/Cocoanetics/ShellKit",
                 .upToNextMinor(from: "0.1.2")),

        // swift-markdown supplies the CommonMark + GFM AST used by
        // GlamKit. We picked it directly rather than going through
        // Cocoanetics/SwiftText — SwiftText only re-exports it with
        // an HTML renderer (different output format than ours), and
        // we'd inherit its libxml2 / OCR / PDF trait surface for no
        // ANSI-side benefit.
        .package(url: "https://github.com/swiftlang/swift-markdown",
                 from: "0.7.0"),

        // SQLiteKit — the SQLite SDK (vendored amalgamation + sqlite-vec +
        // FTS5), extracted from this repo into its own package so it can be
        // versioned independently and consumed with a minimal closure. Backs
        // the `sqlite3` shell port. Our `FTS5` / `SQLiteVec` traits forward to
        // SQLiteKit's same-named traits; off unless the consumer opts in (see
        // the `traits:` block above). 0.x: `upToNextMinor`, as for ShellKit.
        .package(url: "https://github.com/Cocoanetics/SQLiteKit",
                 .upToNextMinor(from: "0.1.0"),
                 traits: [
                     .trait(name: "FTS5", condition: .when(traits: ["FTS5"])),
                     .trait(name: "SQLiteVec", condition: .when(traits: ["SQLiteVec"])),
                 ]),
    ],
    targets: androidFiltered(targets: [
        // MARK: ForgeKit (host-agnostic plumbing)
        // No ArgumentParser dependency: ForgeKit is imported by every SDK
        // library, so pulling ArgumentParser here would drag it (and its
        // libc-overlay module edges) onto every SDK module graph — which
        // tripped a spurious explicit-module scanner cycle on Android.
        // ForgeKit ships `ColorChoice` as a plain value type; command
        // targets that bind it as an `@Option` declare the
        // `ExpressibleByArgument` conformance themselves (see GitCommand).
        .target(
            name: "ForgeKit",
            dependencies: [
                .product(name: "ShellKit", package: "ShellKit"),
                // Linux secret persistence via libsecret (Secret Service).
                // The CSecretShim edge is host-gated — see
                // `forgeKitSecretDependencies` near the top of this file
                // (issue #80). The CLibSecret systemLibrary it pulls in must
                // not even be *declared* off-Linux, or SwiftPM probes its
                // `pkgConfig` on every host.
            ] + forgeKitSecretDependencies,
            path: "Sources/ForgeKit",
            linkerSettings: [
                // Windows secret persistence: Credential Manager
                // (CredReadW/CredWriteW/CredDeleteW live in Advapi32).
                .linkedLibrary("Advapi32", .when(platforms: [.windows])),
            ]
        ),
        .testTarget(
            name: "ForgeKitTests",
            dependencies: ["ForgeKit", "SwiftPortsTestSupport"]
        ),

        // MARK: SwiftPortsTestSupport (issue #340)
        // Where test fixtures are made: one directory per test process under
        // `$TMPDIR` (Apple's `FileManager.temporaryDirectory` ignores it),
        // removed at exit; `ScopedTemporaryDirectory` goes with its last
        // reference. Foundation-only, so it builds on every platform.
        .target(
            name: "SwiftPortsTestSupport",
            path: "Tests/SwiftPortsTestSupport"
        ),
        .testTarget(
            name: "SwiftPortsTestSupportTests",
            dependencies: ["SwiftPortsTestSupport"]
        ),

        // MARK: libsecret shim (Linux secret persistence)
        // The CLibSecret systemLibrary + CSecretShim targets are host-gated
        // and live in `secretTargets` near the top of this file (issue #80) —
        // they must not be *declared* off-Linux, or SwiftPM/Xcode probe
        // CLibSecret's `pkgConfig` during resolution on every host (a spurious
        // `brew install libsecret` note on macOS). They're appended to this
        // `targets:` array below via `+ secretTargets`.

        // MARK: ZipKit umbrella
        .target(
            name: "ZipKit",
            dependencies: [
                .product(name: "ShellKit", package: "ShellKit"),
                .product(name: "Archive", package: "swift-archive"),
            ],
            path: "Sources/ZipKit/Lib"
        ),
        .target(
            name: "ZipCommand",
            dependencies: [
                "ZipKit",
                .product(name: "ShellKit", package: "ShellKit"),
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
            ],
            path: "Sources/ZipKit/ZipCommand"
        ),
        .target(
            name: "UnzipCommand",
            dependencies: [
                "ZipKit",
                .product(name: "ShellKit", package: "ShellKit"),
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
            ],
            path: "Sources/ZipKit/UnzipCommand"
        ),
        .executableTarget(
            name: "zip",
            dependencies: ["ZipCommand"],
            path: "Sources/ZipKit/zip"
        ),
        .executableTarget(
            name: "unzip",
            dependencies: ["UnzipCommand"],
            path: "Sources/ZipKit/unzip"
        ),
        .testTarget(
            name: "ZipKitTests",
            dependencies: [
                "ZipKit", "SwiftPortsTestSupport",
                // Same rationale as TarKitTests — needed to write
                // malicious zips for the path-traversal extract guards.
                .product(name: "Archive", package: "swift-archive"),
            ]
        ),
        .testTarget(
            name: "ZipTests",
            dependencies: [
                .target(name: "ZipCommand", condition: .when(platforms: commandTestPlatforms)),
                "ZipKit",
            ]
        ),
        .testTarget(
            name: "UnzipTests",
            dependencies: [
                .target(name: "UnzipCommand", condition: .when(platforms: commandTestPlatforms)),
                "ZipKit",
            ]
        ),

        // MARK: TarKit umbrella
        .target(
            name: "TarKit",
            dependencies: [
                .product(name: "ShellKit", package: "ShellKit"),
                .product(name: "Archive", package: "swift-archive"),
            ],
            path: "Sources/TarKit/Lib"
        ),
        .target(
            name: "TarCommand",
            dependencies: [
                "TarKit",
                .product(name: "ShellKit", package: "ShellKit"),
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
            ],
            path: "Sources/TarKit/TarCommand"
        ),
        .executableTarget(
            name: "tar",
            dependencies: ["TarCommand"],
            path: "Sources/TarKit/tar"
        ),
        .testTarget(
            name: "TarKitTests",
            dependencies: [
                "TarKit", "SwiftPortsTestSupport",
                // Direct libarchive access so tests can mint archives
                // with hostile entry names that our own create() refuses
                // to produce — needed to verify the extract path-
                // traversal guards.
                .product(name: "Archive", package: "swift-archive"),
            ]
        ),
        .testTarget(
            name: "TarTests",
            dependencies: [
                .target(name: "TarCommand", condition: .when(platforms: commandTestPlatforms)),
                "TarKit",
            ]
        ),

        // MARK: GzipKit umbrella
        // Uses zlib directly (via the local CZlib systemLibrary) rather
        // than libarchive — libarchive's read side excludes `raw` format
        // by default, so a pure single-file gzip stream written with
        // libarchive's raw+gzip filter can't be parsed back by the same
        // wrapper. zlib's own inflate/deflate handle gzip framing
        // natively (`MAX_WBITS + 16` for write, `+ 32` for read auto-
        // detection) and zlib is already on every platform we target.
        .systemLibrary(
            name: "CZlib",
            path: "Sources/CZlib",
            // No `pkgConfig:`. On an Android cross-build SwiftPM runs HOST
            // pkg-config, which injects `-L/usr/lib/x86_64-linux-gnu -lz`
            // into the link; the host libz then pulls host glibc (no
            // Bionic __libc_init/__errno/__assert2) and breaks the xctest
            // link. The modulemap's `link "z"` already adds `-lz`, resolved
            // against the active sysroot; zlib.h is a default system header
            // (and the Windows CI passes the vcpkg include path), so zlib
            // is still found on every platform without pkg-config.
            providers: [
                .brew(["zlib"]),
                .apt(["zlib1g-dev"]),
            ]
        ),
        .systemLibrary(
            name: "CBzip2",
            path: "Sources/CBzip2",
            // Debian/Ubuntu ships no bzip2.pc. The modulemap links bz2;
            // headers are in the system SDK/include paths (vcpkg on Windows).
            providers: [
                .brew(["bzip2"]),
                .apt(["libbz2-dev"]),
            ]
        ),
        // CLZMA + CLz4 are NOT declared here: they're Linux/Windows-only
        // (Apple platforms back XzKit / Lz4Kit with Compression.framework),
        // so they're host-gated in `compressionShimTargets` near the top of
        // this file and appended below via `+ compressionShimTargets`
        // (issue #80) — otherwise their `pkgConfig` (liblzma / liblz4) is
        // probed on macOS, where the CI installs neither, printing spurious
        // `brew install xz` / `brew install lz4` notes. CZstd is host-gated
        // the same way (issue #320): on macOS ZstdKit compiles facebook/zstd
        // from source instead of pkg-config'ing Homebrew's libzstd. CBzip2
        // stays declared unconditionally: it has no `pkgConfig:` and links
        // the SDK's libbz2 on macOS.
        .target(
            name: "GzipKit",
            dependencies: ["CZlib", .product(name: "ShellKit", package: "ShellKit")],
            path: "Sources/GzipKit/Lib"
        ),
        .target(
            name: "GzipCommand",
            dependencies: [
                "GzipKit",
                .product(name: "ShellKit", package: "ShellKit"),
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
            ],
            path: "Sources/GzipKit/GzipCommand"
        ),
        .executableTarget(
            name: "gzip",
            dependencies: ["GzipCommand"],
            path: "Sources/GzipKit/gzip"
        ),
        .executableTarget(
            name: "gunzip",
            dependencies: ["GzipCommand"],
            path: "Sources/GzipKit/gunzip"
        ),
        .executableTarget(
            name: "zcat",
            dependencies: ["GzipCommand"],
            path: "Sources/GzipKit/zcat"
        ),
        .testTarget(
            name: "GzipKitTests",
            dependencies: ["GzipKit", "SwiftPortsTestSupport"]
        ),
        .testTarget(
            name: "GzipTests",
            dependencies: [
                .target(name: "GzipCommand", condition: .when(platforms: commandTestPlatforms)),
                "GzipKit",
            ]
        ),

        // MARK: Bzip2Kit umbrella
        // libbz2 isn't in the iOS / tvOS / watchOS / visionOS SDK, and
        // Android NDK doesn't ship `<bzlib.h>` either. Gate the
        // CBzip2 dep so SwiftPM doesn't try to honor `link "bz2"` on
        // those platforms — the kit's source-level `#if` already
        // empties the module on those platforms; this prevents the
        // link directive from leaking through.
        .target(
            name: "Bzip2Kit",
            dependencies: [
                .product(name: "ShellKit", package: "ShellKit"),
                .target(name: "CBzip2",
                        condition: .when(platforms: [.macOS, .linux, .windows])),
            ],
            path: "Sources/Bzip2Kit/Lib"
        ),
        .target(
            name: "Bzip2Command",
            dependencies: [
                "Bzip2Kit",
                .product(name: "ShellKit", package: "ShellKit"),
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
            ],
            path: "Sources/Bzip2Kit/Bzip2Command"
        ),
        .executableTarget(
            name: "bzip2",
            dependencies: ["Bzip2Command"],
            path: "Sources/Bzip2Kit/bzip2"
        ),
        .executableTarget(
            name: "bunzip2",
            dependencies: ["Bzip2Command"],
            path: "Sources/Bzip2Kit/bunzip2"
        ),
        .executableTarget(
            name: "bzcat",
            dependencies: ["Bzip2Command"],
            path: "Sources/Bzip2Kit/bzcat"
        ),
        .testTarget(
            name: "Bzip2KitTests",
            dependencies: ["Bzip2Kit", "SwiftPortsTestSupport"]
        ),
        .testTarget(
            name: "Bzip2Tests",
            dependencies: ["Bzip2Command", "Bzip2Kit"]
        ),

        // MARK: XzKit umbrella
        // Apple platforms (macOS / iOS / tvOS / watchOS / visionOS)
        // back the engine with `Compression.framework`'s LZMA path,
        // which produces and consumes real `.xz` byte streams. Linux
        // / Windows still use system `liblzma` via the CLZMA shim.
        // Android stays gated out — no NDK liblzma and no Compression
        // framework either.
        .target(
            name: "XzKit",
            dependencies: [
                .product(name: "ShellKit", package: "ShellKit"),
                // CLZMA edge is host-gated — see `xzKitShimDependencies` near
                // the top of this file (issue #80).
            ] + xzKitShimDependencies,
            path: "Sources/XzKit/Lib"
        ),
        .target(
            name: "XzCommand",
            dependencies: [
                "XzKit",
                .product(name: "ShellKit", package: "ShellKit"),
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
            ],
            path: "Sources/XzKit/XzCommand"
        ),
        .executableTarget(
            name: "xz",
            dependencies: ["XzCommand"],
            path: "Sources/XzKit/xz"
        ),
        .executableTarget(
            name: "unxz",
            dependencies: ["XzCommand"],
            path: "Sources/XzKit/unxz"
        ),
        .executableTarget(
            name: "xzcat",
            dependencies: ["XzCommand"],
            path: "Sources/XzKit/xzcat"
        ),
        .testTarget(
            name: "XzKitTests",
            dependencies: ["XzKit", "SwiftPortsTestSupport"]
        ),
        .testTarget(
            name: "XzTests",
            dependencies: ["XzCommand", "XzKit"]
        ),

        // MARK: ZstdKit umbrella
        // macOS compiles facebook/zstd's `libzstd` product from source for
        // the package deployment target, so no Homebrew libzstd dylib is
        // linked (issue #320). Linux / Windows keep the system libzstd via
        // the host-gated CZstd shim (`zstdKitShimDependencies`, issue #80).
        // iOS / tvOS / watchOS / visionOS / Android get neither — the
        // kit's source-level `#if` empties the module there.
        .target(
            name: "ZstdKit",
            dependencies: [
                .product(name: "ShellKit", package: "ShellKit"),
                .product(name: "libzstd", package: "zstd",
                         condition: .when(platforms: [.macOS])),
            ] + zstdKitShimDependencies,
            path: "Sources/ZstdKit/Lib"
        ),
        .target(
            name: "ZstdCommand",
            dependencies: [
                "ZstdKit",
                .product(name: "ShellKit", package: "ShellKit"),
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
            ],
            path: "Sources/ZstdKit/ZstdCommand"
        ),
        .executableTarget(
            name: "zstd",
            dependencies: ["ZstdCommand"],
            path: "Sources/ZstdKit/zstd"
        ),
        .executableTarget(
            name: "unzstd",
            dependencies: ["ZstdCommand"],
            path: "Sources/ZstdKit/unzstd"
        ),
        .executableTarget(
            name: "zstdcat",
            dependencies: ["ZstdCommand"],
            path: "Sources/ZstdKit/zstdcat"
        ),
        .testTarget(
            name: "ZstdKitTests",
            dependencies: ["ZstdKit", "SwiftPortsTestSupport"]
        ),
        .testTarget(
            name: "ZstdTests",
            dependencies: ["ZstdCommand", "ZstdKit"]
        ),

        // MARK: Lz4Kit umbrella
        // Apple platforms (macOS / iOS / tvOS / watchOS / visionOS)
        // use Compression.framework's `LZ4_RAW` block coder; Linux
        // / Windows use system liblz4. Both produce standard
        // `.lz4` v1.6.x frames via our Swift framing layer. Android
        // gated out (no liblz4 in NDK).
        .target(
            name: "Lz4Kit",
            dependencies: [
                .product(name: "ShellKit", package: "ShellKit"),
                // CLz4 edge is host-gated — see `lz4KitShimDependencies` near
                // the top of this file (issue #80).
            ] + lz4KitShimDependencies,
            path: "Sources/Lz4Kit/Lib"
        ),
        .target(
            name: "Lz4Command",
            dependencies: [
                "Lz4Kit",
                .product(name: "ShellKit", package: "ShellKit"),
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
            ],
            path: "Sources/Lz4Kit/Lz4Command"
        ),
        .executableTarget(
            name: "lz4",
            dependencies: ["Lz4Command"],
            path: "Sources/Lz4Kit/lz4"
        ),
        .executableTarget(
            name: "unlz4",
            dependencies: ["Lz4Command"],
            path: "Sources/Lz4Kit/unlz4"
        ),
        .executableTarget(
            name: "lz4cat",
            dependencies: ["Lz4Command"],
            path: "Sources/Lz4Kit/lz4cat"
        ),
        .testTarget(
            name: "Lz4KitTests",
            dependencies: ["Lz4Kit", "SwiftPortsTestSupport"]
        ),
        .testTarget(
            name: "Lz4Tests",
            dependencies: ["Lz4Command", "Lz4Kit"]
        ),

        // MARK: JqKit umbrella
        // Pure-Swift jq engine ported from SwiftBash. Recursive-descent
        // parser + evaluator over Foundation's `JSONSerialization`, no
        // system C dependency — the same code runs on every platform we
        // ship to (macOS / iOS / tvOS / watchOS / visionOS / Linux /
        // Windows / Android), so no platform gating is needed at the
        // module level. The `jq` executable target compiles everywhere
        // for the same reason; on Apple-mobile it builds as a never-
        // invoked binary, matching how we treat the rest of our CLIs.
        .target(
            name: "JqKit",
            dependencies: [
                .product(name: "ShellKit", package: "ShellKit"),
            ],
            path: "Sources/JqKit/Lib"
        ),
        .target(
            name: "JqCommand",
            dependencies: [
                "JqKit",
                .product(name: "ShellKit", package: "ShellKit"),
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
            ],
            path: "Sources/JqKit/JqCommand"
        ),
        .executableTarget(
            name: "jq",
            dependencies: ["JqCommand"],
            path: "Sources/JqKit/jq"
        ),
        .testTarget(
            name: "JqKitTests",
            dependencies: ["JqKit"]
        ),
        .testTarget(
            name: "JqTests",
            dependencies: [
                .target(name: "JqCommand", condition: .when(platforms: commandTestPlatforms)),
                "JqKit",
            ]
        ),

        // MARK: GlamKit umbrella
        // Markdown → ANSI renderer matching glamour's stylesheet model.
        // The library accepts a `GLAMOUR_STYLE`-shaped style JSON (same
        // schema as upstream), reads terminal capability through
        // `ForgeKit.TTY` / `Glam.Terminal`, and emits an indented,
        // word-wrapped, hyperlink-aware ANSI stream. Used by gh/glab
        // for PR / issue / release body rendering and from the `glam`
        // CLI for piped input.
        .target(
            name: "GlamKit",
            dependencies: [
                "ForgeKit",
                .product(name: "ShellKit", package: "ShellKit"),
                .product(name: "Markdown", package: "swift-markdown"),
            ],
            path: "Sources/GlamKit/Lib",
            resources: [
                // `.process` (not `.copy`) so the JSON files land at
                // the bundle root rather than inside a `Resources/`
                // subdirectory — that name is reserved in iOS
                // framework bundles and trips the codesign step at
                // CI time (`bundle format unrecognized`). Resource
                // lookups via `Bundle.module.url(forResource:
                // withExtension:)` still find them.
                .process("Style/Resources"),
            ]
        ),
        .target(
            name: "GlamCommand",
            dependencies: [
                "GlamKit",
                .product(name: "ShellKit", package: "ShellKit"),
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
            ],
            path: "Sources/GlamKit/GlamCommand"
        ),
        .executableTarget(
            name: "glam",
            dependencies: ["GlamCommand"],
            path: "Sources/GlamKit/glam"
        ),
        .testTarget(
            name: "GlamKitTests",
            dependencies: ["GlamKit"]
        ),
        .testTarget(
            name: "GlamTests",
            dependencies: [
                .target(name: "GlamCommand", condition: .when(platforms: commandTestPlatforms)),
                "GlamKit",
            ]
        ),

        // MARK: SigstoreKit (issue #341)
        // Port of the sigstore-go verification subset `gh attestation`
        // runs: protobuf-JSON bundles and trusted roots, the TUF client that
        // refreshes them, and the DSSE / Fulcio chain / SCT / Rekor / RFC 3161
        // checks. Flat library, ArgumentParser-free; swift-certificates and
        // swift-asn1 carry the X.509 and DER work, swift-crypto the hashes.
        .target(
            name: "SigstoreKit",
            dependencies: [
                .product(name: "ShellKit", package: "ShellKit"),
                .product(name: "Crypto", package: "swift-crypto"),
                .product(name: "X509", package: "swift-certificates"),
                .product(name: "SwiftASN1", package: "swift-asn1")
            ],
            path: "Sources/SigstoreKit",
            resources: [
                // TUF trust anchors (sigstore-go v1.4.0's and gh's embedded
                // root.json); the trusted roots come through TUF only.
                // `.process` flattens them to the bundle root, like GlamKit.
                .process("TrustedRootData")
            ]
        ),
        // Links swift-crypto's BoringSSL (C++) like GitHubTests — dropped
        // on Android (see `androidDroppedTargets`).
        .testTarget(
            name: "SigstoreKitTests",
            dependencies: [
                "SigstoreKit",
                .product(name: "Crypto", package: "swift-crypto"),
                .product(name: "X509", package: "swift-certificates"),
                .product(name: "SwiftASN1", package: "swift-asn1")
            ],
            resources: [
                .copy("Fixtures")
            ]
        ),

        // MARK: GitHub umbrella
        .target(
            name: "GitHub",
            dependencies: [
                "ForgeKit",
                .product(name: "ShellKit", package: "ShellKit"),
                "ZipKit",
                .product(name: "Logging", package: "swift-log"),
                .product(name: "HTTPTypes", package: "swift-http-types"),
                .product(name: "HTTPTypesFoundation", package: "swift-http-types"),
                .product(name: "Configuration", package: "swift-configuration"),
                .product(name: "Crypto", package: "swift-crypto"),
                .product(name: "Yams", package: "Yams"),
            ],
            path: "Sources/GitHub/Lib"
        ),
        .target(
            name: "GhCommand",
            dependencies: [
                "GzipKit",
                .target(name: "ZstdKit", condition: .when(platforms: [.macOS, .linux, .windows])),
                "GlamKit",
                "GitHub",
                "ForgeKit",
                "JqKit",
                "Lz4Kit",
                .product(name: "ShellKit", package: "ShellKit"),
                // `gh attestation` (issue #341).
                "SigstoreKit",
                .product(name: "Crypto", package: "swift-crypto"),
                "SwiftGit",
                "TarKit",
                "XzKit",
                "ZipKit",
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
            ],
            path: "Sources/GitHub/GhCommand"
        ),
        .executableTarget(
            name: "gh",
            dependencies: ["GhCommand"],
            path: "Sources/GitHub/gh"
        ),
        .testTarget(
            name: "GitHubTests",
            dependencies: [
                "SwiftPortsTestSupport",
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOHTTP1", package: "swift-nio"),
                .product(name: "NIOPosix", package: "swift-nio"),
                "GitHub", "ForgeKit", .product(name: "ShellKit", package: "ShellKit"),
                "JqKit", "Lz4Kit", "TarKit", "XzKit", "ZipKit", "SigstoreKit", "GzipKit",
                .target(name: "ZstdKit", condition: .when(platforms: [.macOS, .linux, .windows])),
            ] + (buildingForAndroid ? [] : ["GhCommand"]),
            resources: [
                .copy("Fixtures"),
            ]
        ),

        // MARK: GitLab umbrella
        .target(
            name: "GitLab",
            dependencies: [
                "ForgeKit",
                .product(name: "ShellKit", package: "ShellKit"),
                .product(name: "Logging", package: "swift-log"),
                .product(name: "HTTPTypes", package: "swift-http-types"),
                .product(name: "HTTPTypesFoundation", package: "swift-http-types"),
            ],
            path: "Sources/GitLab/Lib"
        ),
        .target(
            name: "GlabCommand",
            dependencies: [
                "GlamKit",
                "GitLab",
                "ForgeKit",
                "JqKit",
                .product(name: "ShellKit", package: "ShellKit"),
                "SwiftGit",
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
            ],
            path: "Sources/GitLab/GlabCommand"
        ),
        .executableTarget(
            name: "glab",
            dependencies: ["GlabCommand"],
            path: "Sources/GitLab/glab"
        ),
        .testTarget(
            name: "GitLabTests",
            dependencies: ["GitLab", "ForgeKit", "SwiftPortsTestSupport",
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOHTTP1", package: "swift-nio"),
                .product(name: "NIOPosix", package: "swift-nio")]
                + (buildingForAndroid ? [] : ["GlabCommand"])
            // Re-add `resources: [.copy("Fixtures")]` once Tests/GitLabTests/Fixtures
            // has any tracked files; the empty dir doesn't survive git checkout.
        ),

        // MARK: CLibgit2Shim — typed C wrappers for the variadic
        // `git_libgit2_opts(int option, ...)` API. Used by the
        // Sandbox ↔ libgit2 env-bridge in SwiftGit's
        // `Libgit2Sandboxing` actor.
        .target(
            name: "CLibgit2Shim",
            dependencies: [
                .product(name: "CGitKit", package: "GitKit"),
            ],
            path: "Sources/CLibgit2Shim",
            publicHeadersPath: "include"
        ),

        // MARK: SwiftGit umbrella (libgit2-backed GitClient + `git` CLI)
        // The pure libgit2 Swift SDK (the `Repository` handle + operations)
        // lives upstream in Cocoanetics/GitKit (its `GitKit` product) —
        // extracted from here via the staged refactor in GitKit#3. This repo
        // keeps `SwiftGit`, the sandbox-aware `GitClient` face: each
        // operation authorizes paths via `Shell.authorize`, bridges sandbox
        // env to libgit2's process-global options (`Libgit2Sandboxing`),
        // opens a `Repository`, and delegates.
        .target(
            name: "SwiftGit",
            dependencies: [
                "CLibgit2Shim",
                "ForgeKit",
                .product(name: "ShellKit", package: "ShellKit"),
                // `git archive` rides GitKit's trait-gated
                // `Repository.archive` (see the GitKit package entry's
                // `Archive` trait) — no direct libarchive dependency here.
                .product(name: "GitKit", package: "GitKit"),
                .product(name: "CGitKit", package: "GitKit"),
            ],
            path: "Sources/SwiftGit/Lib"
        ),
        .target(
            name: "GitCommand",
            dependencies: [
                "SwiftGit",
                "GitLFSKit",
                "ForgeKit",
                .product(name: "ShellKit", package: "ShellKit"),
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
                .product(name: "CGitKit", package: "GitKit"),
            ],
            path: "Sources/SwiftGit/GitCommand"
        ),
        .executableTarget(
            name: "git",
            dependencies: ["GitCommand", "GitKitSSH", .product(name: "ShellKit", package: "ShellKit")],
            path: "Sources/SwiftGit/git"
        ),
        .testTarget(
            name: "SwiftGitTests",
            dependencies: ["SwiftGit", "ForgeKit", "TarKit", "SwiftPortsTestSupport"]
        ),
        .testTarget(
            name: "GitCommandTests",
            dependencies: [
                .target(name: "GitCommand", condition: .when(platforms: commandTestPlatforms)),
                "SwiftGit", "ForgeKit", "SwiftPortsCommands", "SSHKit", "SwiftPortsTestSupport",
                // The in-process LFS server for `git push` and LFS transfer oracles.
                "GitLFSTestSupport", "GitLFSKit",
                // `Shell.parsableCommand`, to run git the way a host shell does.
                .product(name: "ShellCommandKit", package: "ShellKit"),
            ]
        ),

        // MARK: GitLFSKit (git-lfs SDK)
        // Accessing C's mutable `environ` global directly is rejected by
        // Swift 6.4's Android concurrency checks. This function-only shim
        // preserves the process environment's original order on every host.
        .target(
            name: "CGitLFSEnvironment",
            path: "Sources/GitLFSKit/CGitLFSEnvironment",
            publicHeadersPath: "include"
        ),
        // No ArgumentParser dependency; stays in the Android build.
        .target(
            name: "GitLFSKit",
            dependencies: lfsUploadDependencies + [
                "CGitLFSEnvironment",
                "SwiftGit",
                .product(name: "CGitKit", package: "GitKit"),
                "SSHKit",
                .product(name: "ShellKit", package: "ShellKit"),
                .product(name: "Crypto", package: "swift-crypto"),
                .product(name: "HTTPTypes", package: "swift-http-types"),
                .product(name: "HTTPTypesFoundation", package: "swift-http-types"),
            ],
            path: "Sources/GitLFSKit/Lib"
        ),
        // In-process Git LFS server for local and downstream tests (issues #199, #278).
        // NIOHTTP1, NIOCore, NIOPosix, and Crypto are linked here. GitLFSKit is unchanged.
        // GitLFSKitTests and GitCommandTests import the server for LFS transfers
        // (issue #238) and `git push`'s LFS upload (issue #234).
        .target(
            name: "GitLFSTestSupport",
            dependencies: [
                .product(name: "NIOHTTP1", package: "swift-nio"),
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOPosix", package: "swift-nio"),
                .product(name: "Crypto", package: "swift-crypto"),
            ],
            path: "Tests/GitLFSTestSupport"
        ),
        .testTarget(
            name: "GitLFSKitTests",
            dependencies: [
                "GitLFSKit",
                "GitLFSTestSupport",
                "SSHTestSupport",
                "SwiftGit",
                "SwiftPortsTestSupport",
                .product(name: "ShellKit", package: "ShellKit"),
            ]
        ),
        .testTarget(
            name: "GitLFSTestSupportTests",
            dependencies: [
                "GitLFSTestSupport",
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOHTTP1", package: "swift-nio"),
                .product(name: "NIOPosix", package: "swift-nio"),
                .product(name: "Crypto", package: "swift-crypto"),
            ]
        ),

        // MARK: RipgrepKit umbrella
        // Pure-Swift recursive code search. The library has no system
        // dependency (regex compiles through Foundation's
        // `NSRegularExpression`, file traversal goes through
        // FileManager + raw POSIX `readdir`-free APIs). The CLI lives
        // in `RgCommand` so SwiftBash and other embedders can register
        // `rg` as a builtin without pulling in the executable target.
        .target(
            name: "RipgrepKit",
            dependencies: [
                "ForgeKit",
                .product(name: "ShellKit", package: "ShellKit"),
            ],
            path: "Sources/RipgrepKit/Lib"
        ),
        .target(
            name: "RgCommand",
            dependencies: [
                "RipgrepKit",
                "ForgeKit",
                .product(name: "ShellKit", package: "ShellKit"),
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
            ],
            path: "Sources/RipgrepKit/RgCommand"
        ),
        .executableTarget(
            name: "rg",
            dependencies: ["RgCommand"],
            path: "Sources/RipgrepKit/rg"
        ),
        .testTarget(
            name: "RipgrepKitTests",
            dependencies: ["RipgrepKit", "SwiftPortsTestSupport"]
        ),
        .testTarget(
            name: "RgTests",
            dependencies: [
                .target(name: "RgCommand", condition: .when(platforms: commandTestPlatforms)),
                "RipgrepKit", "SwiftPortsTestSupport",
            ]
        ),

        // MARK: FdKit umbrella
        // Pure-Swift recursive file finder. Depends on RipgrepKit so
        // the Walker / IgnoreSet / GitignoreGlob machinery is shared,
        // keeping ignore-rule semantics identical across the two
        // tools.
        .target(
            name: "FdKit",
            dependencies: [
                "ForgeKit",
                "RipgrepKit",
                .product(name: "ShellKit", package: "ShellKit"),
            ],
            path: "Sources/FdKit/Lib"
        ),
        .target(
            name: "FdCommand",
            dependencies: [
                "FdKit",
                "ForgeKit",
                "RipgrepKit",
                .product(name: "ShellKit", package: "ShellKit"),
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
            ],
            path: "Sources/FdKit/FdCommand"
        ),
        .executableTarget(
            name: "fd",
            dependencies: ["FdCommand"],
            path: "Sources/FdKit/fd"
        ),
        .testTarget(
            name: "FdKitTests",
            dependencies: ["FdKit", "RipgrepKit", "SwiftPortsTestSupport"]
        ),
        .testTarget(
            name: "FdTests",
            dependencies: [
                .target(name: "FdCommand", condition: .when(platforms: commandTestPlatforms)),
                "FdKit", "RipgrepKit", "SwiftPortsTestSupport",
            ]
        ),

        // MARK: SSHKit (issue #112)
        // In-process SSH client engine on mainline apple/swift-nio-ssh.
        // Pure library for now — no ArgumentParser dependency, so the
        // library itself isn't in `androidDroppedTargets` (same as
        // `GitHub`, which shares this same `Crypto` dependency). But
        // `SSHKitTests` links that `Crypto` product's BoringSSL C++
        // target into its xctest bundle, which pollutes the Android
        // cross-link exactly like `GitHubTests` — so it's listed there.
        // NIO/NIOSSH are otherwise a first-ever dependency family for
        // this repo; their Android/Windows buildability beyond that is
        // unverified (see Docs/SSH.md).
        .target(
            name: "SSHKit",
            dependencies: [
                .product(name: "ShellKit", package: "ShellKit"),
                .product(name: "NIOSSH", package: "swift-nio-ssh"),
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOPosix", package: "swift-nio"),
                .product(name: "Crypto", package: "swift-crypto"),
                // `AES._CTR`, for decrypting `aes256-ctr`-encrypted `openssh-key-v1` files
                // (issue #115) — `Crypto` itself only ships AES-GCM.
                .product(name: "_CryptoExtras", package: "swift-crypto"),
            ],
            path: "Sources/SSHKit/Lib"
        ),
        // Throwaway, unprivileged OpenSSH `sshd` on an ephemeral loopback port, plus
        // client-identity, `known_hosts` and `ssh_config` helpers (issue #292).
        // Foundation-only and macOS/Linux-only (it spawns the system `sshd`).
        // SSHKitTests, GitKitSSHTests and GitLFSKitTests share it; downstream
        // packages link the product from their own test targets.
        .target(
            name: "SSHTestSupport",
            dependencies: ["SwiftPortsTestSupport"],
            path: "Tests/SSHTestSupport"
        ),
        .testTarget(
            name: "SSHTestSupportTests",
            dependencies: ["SSHTestSupport", "SwiftPortsTestSupport"]
        ),
        .testTarget(
            name: "SSHKitTests",
            dependencies: [
                "SSHKit", "SSHTestSupport", "SwiftPortsTestSupport",
                // `EmbeddedChannel`, for `SSHClientCancellationTests`' socket-adoption race.
                .product(name: "NIOEmbedded", package: "swift-nio"),
            ],
            resources: [
                .copy("Fixtures"),
            ]
        ),
        .target(
            name: "SSHCommand",
            dependencies: [
                "SSHKit",
                "ForgeKit",
                .product(name: "ShellKit", package: "ShellKit"),
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
            ],
            path: "Sources/SSHKit/SSHCommand"
        ),
        .target(
            name: "SSHKeygenCommand",
            dependencies: [
                "SSHKit",
                .product(name: "ShellKit", package: "ShellKit"),
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
            ],
            path: "Sources/SSHKit/SSHKeygenCommand"
        ),
        .executableTarget(
            name: "ssh-keygen", dependencies: ["SSHKeygenCommand"], path: "Sources/SSHKit/ssh-keygen"
        ),
        .testTarget(
            name: "SSHKeygenTests",
            dependencies: [
                "SSHKeygenCommand", "SSHKit", "SwiftPortsTestSupport",
                .product(name: "ShellKit", package: "ShellKit")
            ]
        ),
        .executableTarget(
            name: "ssh",
            dependencies: ["SSHCommand"],
            path: "Sources/SSHKit/ssh"
        ),
        .testTarget(
            name: "SSHTests",
            dependencies: [
                .target(name: "SSHCommand", condition: .when(platforms: commandTestPlatforms)),
                // The throwaway `sshd` for the supplied-identity login (issue #349).
                "SSHKit", "SSHTestSupport",
                "SwiftPortsTestSupport",
                .product(name: "ShellKit", package: "ShellKit"),
            ]
        ),

        // MARK: GitKitSSH (issue #113)
        // Flat library: GitKit's `GitSSHTransportProvider` hook (GitKit
        // 2.2.0) implemented over `SSHKit`'s exec channel. Bridges
        // SSHKit's async stdin/stdout to the synchronous, libgit2-driven
        // `GitSSHChannel` contract via a dedicated task executor + semaphore
        // (see ForgeKit's `BlockingBridge`) — never by `await`ing from the calling
        // thread itself, which the contract documents as the deadlock to
        // avoid. Not in `androidDroppedTargets`: depends only on SSHKit
        // and GitKit, both of which already build there.
        .target(
            name: "GitKitSSH",
            dependencies: [
                "SSHKit",
                // `BlockingBridge`, shared with SwiftGit's signer.
                "ForgeKit",
                .product(name: "ShellKit", package: "ShellKit"),
                .product(name: "GitKit", package: "GitKit"),
            ],
            path: "Sources/GitKitSSH"
        ),
        // Links SSHKit's `Crypto` product (BoringSSL, C++) transitively,
        // same as `SSHKitTests`/`GitHubTests` — dropped on Android there.
        .testTarget(
            name: "GitKitSSHTests",
            dependencies: [
                "GitKitSSH", "SSHKit", "ForgeKit", "SSHTestSupport", "SwiftPortsTestSupport",
                .product(name: "GitKit", package: "GitKit"),
                // Issue #300's stalled-push regression drives real pushes through SwiftGit's
                // native-operation boundary; its loopback peer is a bare NIO listener.
                "SwiftGit",
                .product(name: "ShellKit", package: "ShellKit"),
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOPosix", package: "swift-nio"),
            ]
        ),

        // MARK: SQLiteKit umbrella (issue #43)
        // The `sqlite3` shell port over the external Cocoanetics/SQLiteKit SDK.
        // The SDK — the vendored amalgamation + the CSQLiteShim / CSQLiteVec C
        // targets + Swift glue — lives in that package; this repo owns the
        // shell port and both faces. The Linux / Android engine link libs
        // (m / dl / pthread) come from SQLiteKit's own linker settings,
        // propagated through the dependency.
        //
        // `Sqlite3Shell` — the argv parser / dot-command / REPL driver
        // (`Sqlite3Executable`, ArgumentParser-free, IO-routed through
        // `ShellKit.Shell.current`) plus its ShellKit-`Command` face
        // (`Sqlite3Builtin`). Builds on every platform — Android included — so
        // a host shell can install a working `sqlite3` everywhere. SwiftBash
        // drives `sqlite3` in-process from this target's product.
        .target(
            name: "Sqlite3Shell",
            dependencies: [
                .product(name: "SQLiteKit", package: "SQLiteKit"),
                .product(name: "ShellKit", package: "ShellKit"),
            ],
            path: "Sources/SQLiteKit/Sqlite3Shell"
        ),
        // The ArgumentParser wrapper — the `Sqlite3` command type over the
        // local `Sqlite3Shell` driver. The macOS-CLI face; dropped on Android
        // with the rest of the command layer (see `androidDroppedTargets`).
        .target(
            name: "Sqlite3Command",
            dependencies: [
                "Sqlite3Shell",
                .product(name: "ShellKit", package: "ShellKit"),
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
            ],
            path: "Sources/SQLiteKit/Sqlite3Command"
        ),
        .executableTarget(
            name: "sqlite3",
            dependencies: ["Sqlite3Command"],
            path: "Sources/SQLiteKit/sqlite3"
        ),
        // Drives `Sqlite3Executable` directly (no ArgumentParser), so it runs
        // on every platform — Android included — exercising the shell port on
        // the emulator in CI.
        .testTarget(
            name: "Sqlite3Tests",
            dependencies: [
                "Sqlite3Shell", "SwiftPortsTestSupport",
                .product(name: "SQLiteKit", package: "SQLiteKit"),
            ]
        ),

        // MARK: SwiftPortsCommands — the shellkit face of the CLI ports
        // Vends every ArgumentParser-backed port as a ready-to-install ShellKit
        // `Command`, bridged through ShellKit's own `ShellCommandKit`
        // (`Shell.parsableCommand(_:)`) — no per-host bridge. A host shell
        // (e.g. SwiftBash) installs these as virtual bins. ArgumentParser-
        // bearing ⇒ dropped on Android (see `androidDroppedTargets`); the
        // ArgumentParser-free `sqlite3` face is in `Sqlite3Shell` and survives.
        .target(
            name: "SwiftPortsCommands",
            dependencies: [
                .product(name: "ShellCommandKit", package: "ShellKit"),
                "JqCommand", "RgCommand", "FdCommand",
                "GhCommand", "GlabCommand", "GitCommand",
                "TarCommand", "ZipCommand", "UnzipCommand",
                "GzipCommand", "Bzip2Command", "XzCommand",
                "ZstdCommand", "Lz4Command",
                "SSHCommand",
                "SSHKeygenCommand",
            ],
            path: "Sources/SwiftPortsCommands"
        )
    // Host-gated system-library shims (issue #80) are passed via `plus:`
    // (not concatenated onto this literal — see `androidFiltered` above).
    // They're empty off-host, so they add nothing on macOS/iOS and are never
    // probed there. None are in `androidDroppedTargets`, so the filter passes
    // them through on the Android (Linux-host) build, where their
    // `.when(platforms:)` consuming edges prune them for the Android slice.
    ], plus: secretTargets + compressionShimTargets + lfsUploadTargets)
)
