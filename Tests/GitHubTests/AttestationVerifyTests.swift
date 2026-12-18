#if !os(Android)  // command tests depend on ArgumentParser
import ArgumentParser
import Foundation
import ShellKit
import SigstoreKit
import Testing
@testable import GhCommand

/// `gh attestation verify` on Cocoanetics/Post v1.12.0's real attestation,
/// offline: the recorded bundle via `--bundle`, the recorded trusted roots
/// in place of TUF. Expected output is upstream gh 2.104.0's.
@Suite struct AttestationVerifyTests {
    private struct Run {
        let status: ExitCode?
        let output: AttestationOutput
    }

    private func verify(
        _ arguments: [String], tty: Bool = true, digest: String = AttestationFixtures.postDigest,
        trustedRoots: TrustedRootSource = RecordedTrustedRoots()
    ) async throws -> Run {
        let output = AttestationOutput()
        let command = try AttestationVerify.parse(arguments)
        let status = try await command.execute(
            logger: output.logger(tty: tty),
            apiClient: { throw AttestationError("no API client in offline tests") },
            trustedRoots: trustedRoots,
            localTimeZone: AttestationFixtures.utcPlusOne,
            digest: AttestationFixtures.digest(digest))
        return Run(status: status, output: output)
    }

    private func expectedSuccess(bundle: String, policy: String) -> String {
        """
        Loaded digest sha256:\(AttestationFixtures.postDigest) for file://post-1.12.0-macos.zip
        Loaded 1 attestations from \(bundle)

        The following policy criteria will be enforced:
        \(policy)
        ✓ Verification succeeded!

        The following 1 attestation matched the policy criteria

        - Attestation #1
          - Build repo:..... Cocoanetics/Post
          - Build workflow:. .github/workflows/release-binaries.yml@refs/tags/v1.12.0
          - Signer repo:.... Cocoanetics/Post
          - Signer workflow: .github/workflows/release-binaries.yml@refs/tags/v1.12.0


        """
    }

    @Test func passesForRepository() async throws {
        let bundle = try AttestationFixtures.bundleFile()
        let run = try await verify(["post-1.12.0-macos.zip", "-R", "Cocoanetics/Post", "--bundle", bundle])
        #expect(run.status == nil)
        #expect(run.output.out.isEmpty)
        #expect(run.output.err == expectedSuccess(bundle: bundle, policy: """
            - Predicate type must match:................ https://slsa.dev/provenance/v1
            - Source Repository Owner URI must match:... https://github.com/Cocoanetics
            - Source Repository URI must match:......... https://github.com/Cocoanetics/Post
            - Subject Alternative Name must match regex: (?i)^https://github\\.com/Cocoanetics/Post/
            - OIDC Issuer must match:................... https://token.actions.githubusercontent.com

            """))
    }

    @Test func passesForOwner() async throws {
        let bundle = try AttestationFixtures.bundleFile()
        let run = try await verify(["post-1.12.0-macos.zip", "--owner", "Cocoanetics", "--bundle", bundle])
        #expect(run.status == nil)
        #expect(run.output.err == expectedSuccess(bundle: bundle, policy: """
            - Predicate type must match:................ https://slsa.dev/provenance/v1
            - Source Repository Owner URI must match:... https://github.com/Cocoanetics
            - Subject Alternative Name must match regex: (?i)^https://github\\.com/Cocoanetics/
            - OIDC Issuer must match:................... https://token.actions.githubusercontent.com

            """))
    }

    @Test func passesForSignerWorkflow() async throws {
        let bundle = try AttestationFixtures.bundleFile()
        let run = try await verify([
            "post-1.12.0-macos.zip", "-R", "Cocoanetics/Post", "--bundle", bundle,
            "--signer-workflow", "Cocoanetics/Post/.github/workflows/release-binaries.yml"
        ])
        #expect(run.status == nil)
        #expect(run.output.err.contains(
            "- Subject Alternative Name must match regex: "
                + #"^https://github\.com/Cocoanetics/Post/\.github/workflows/"#
                + #"release-binaries\.yml(@(refs/.*|[0-9a-fA-F]+))?$"#))
        #expect(run.output.err.contains("✓ Verification succeeded!"))
    }

    @Test func piped() async throws {
        let bundle = try AttestationFixtures.bundleFile()
        let run = try await verify(["post-1.12.0-macos.zip", "-R", "Cocoanetics/Post", "--bundle", bundle], tty: false)
        #expect(run.status == nil)
        #expect(run.output.out.isEmpty)
        #expect(run.output.err.isEmpty)
    }

    @Test func failsForOtherRepository() async throws {
        let bundle = try AttestationFixtures.bundleFile()
        let run = try await verify(["post-1.12.0-macos.zip", "-R", "Cocoanetics/SwiftText", "--bundle", bundle])
        #expect(run.status == ExitCode(1))
        #expect(run.output.err.hasSuffix("""
            - OIDC Issuer must match:................... https://token.actions.githubusercontent.com

            ✗ Sigstore verification failed

            Error: verifying with issuer "sigstore.dev"

            """))
        let piped = try await verify(
            ["post-1.12.0-macos.zip", "-R", "Cocoanetics/SwiftText", "--bundle", bundle], tty: false)
        #expect(piped.output.err == "\nError: verifying with issuer \"sigstore.dev\"\n")
    }

    @Test func failsForOtherSignerWorkflow() async throws {
        let bundle = try AttestationFixtures.bundleFile()
        let run = try await verify([
            "post-1.12.0-macos.zip", "-R", "Cocoanetics/Post", "--bundle", bundle,
            "--signer-workflow", "Cocoanetics/Post/.github/workflows/other.yml"
        ], tty: false)
        #expect(run.status == ExitCode(1))
        #expect(run.output.err == "\nError: verifying with issuer \"sigstore.dev\"\n")
    }

    /// The zip with one byte changed has another digest, which no subject
    /// of the attestation names.
    @Test func failsForAlteredArtifact() async throws {
        let bundle = try AttestationFixtures.bundleFile()
        let run = try await verify(
            ["post-altered.zip", "-R", "Cocoanetics/Post", "--bundle", bundle],
            digest: AttestationFixtures.alteredDigest)
        #expect(run.status == ExitCode(1))
        #expect(run.output.err.contains("Loaded digest sha256:\(AttestationFixtures.alteredDigest) for "
            + "file://post-altered.zip"))
        #expect(run.output.err.hasSuffix("✗ Sigstore verification failed\n\nError: verifying with issuer "
            + "\"sigstore.dev\"\n"))
    }

    @Test func failsForAlteredDSSESignature() async throws {
        let bundle = try AttestationFixtures.bundleFile(at: ["dsseEnvelope", "signatures", 0, "sig"]) {
            JSONEdit.flipBit($0, byte: 10)
        }
        let run = try await verify(["post-1.12.0-macos.zip", "-R", "Cocoanetics/Post", "--bundle", bundle], tty: false)
        #expect(run.status == ExitCode(1))
        #expect(run.output.err == "\nError: verifying with issuer \"sigstore.dev\"\n")
    }

    @Test func failsForAlteredInclusionProof() async throws {
        let path: [Any] = ["verificationMaterial", "tlogEntries", 0, "inclusionProof", "hashes", 3]
        let bundle = try AttestationFixtures.bundleFile(at: path) { JSONEdit.flipBit($0, byte: 0) }
        let run = try await verify(["post-1.12.0-macos.zip", "-R", "Cocoanetics/Post", "--bundle", bundle], tty: false)
        #expect(run.status == ExitCode(1))
        #expect(run.output.err == "\nError: verifying with issuer \"sigstore.dev\"\n")
    }

    /// `--format json` is upstream's output byte for byte.
    @Test func formatJSONMatchesUpstream() async throws {
        let bundle = try AttestationFixtures.bundleFile()
        let run = try await verify(
            ["post-1.12.0-macos.zip", "-R", "Cocoanetics/Post", "--bundle", bundle, "--format", "json"], tty: false)
        #expect(run.status == nil)
        #expect(run.output.out == (try AttestationFixtures.upstreamJSON()))
    }

    @Test func jqFiltersJSON() async throws {
        let bundle = try AttestationFixtures.bundleFile()
        let run = try await verify([
            "post-1.12.0-macos.zip", "-R", "Cocoanetics/Post", "--bundle", bundle, "--format", "json",
            "--jq", ".[0].verificationResult.signature.certificate.buildSignerURI"
        ], tty: false)
        #expect(run.status == nil)
        #expect(run.output.out
            == "https://github.com/Cocoanetics/Post/.github/workflows/release-binaries.yml@refs/tags/v1.12.0\n")
    }

    /// The trusted roots as `trusted-root` prints them: one JSON document
    /// per line.
    private func customTrustedRoots() throws -> Data {
        var roots = Data()
        for repository in [TUFRepository.publicGood, .gitHub] {
            roots.append(try JSONCompact.compact(AttestationFixtures.trustedRootJSON(repository)))
            roots.append(Data("\n".utf8))
        }
        return roots
    }

    /// The recorded trusted roots verify it too when passed as a custom
    /// trusted root.
    @Test func customTrustedRoot() async throws {
        let bundle = try AttestationFixtures.bundleFile()
        let rootsFile = try AttestationFixtures.temporaryFile("trusted_root.jsonl", customTrustedRoots())
        struct NoTUF: TrustedRootSource {
            func trustedRoot(_ repository: TUFRepository) async throws -> TrustedRoot {
                throw AttestationError("TUF must not be used with --custom-trusted-root")
            }
        }
        let run = try await verify([
            "post-1.12.0-macos.zip", "-R", "Cocoanetics/Post", "--bundle", bundle, "--custom-trusted-root", rootsFile
        ], trustedRoots: NoTUF())
        #expect(run.status == nil)
        #expect(run.output.err.contains("✓ Verification succeeded!"))
    }

    /// Relative `--bundle` and `--custom-trusted-root` paths resolve against
    /// the shell's working directory, and neither file is read past the
    /// shell's sandbox.
    @Test func localFilesGoThroughTheShell() async throws {
        let bundle = URL(fileURLWithPath: try AttestationFixtures.bundleFile()).resolvingSymlinksInPath()
        let root = bundle.deletingLastPathComponent()
        try customTrustedRoots().write(to: root.appendingPathComponent("trusted_root.jsonl"))
        let outsideRoots = URL(fileURLWithPath: try AttestationFixtures.temporaryFile(
            "trusted_root.jsonl", customTrustedRoots()))
        let outsideBundle = outsideRoots.deletingLastPathComponent().appendingPathComponent(bundle.lastPathComponent)
        try AttestationFixtures.bundleJSON().write(to: outsideBundle)
        var environment = Environment()
        environment.workingDirectory = root.path
        let shell = Shell(environment: environment, sandbox: .rooted(at: root))
        let artifact = ["post-1.12.0-macos.zip", "-R", "Cocoanetics/Post"]

        let inside = try await shell.withCurrent {
            try await verify(
                artifact + ["--bundle", bundle.lastPathComponent, "--custom-trusted-root", "trusted_root.jsonl"],
                tty: false)
        }
        #expect(inside.status == nil)
        #expect(inside.output.err.isEmpty)

        let deniedBundle = try await shell.withCurrent {
            try await verify(artifact + ["--bundle", outsideBundle.path], tty: false)
        }
        #expect(deniedBundle.status == ExitCode(1))
        #expect(deniedBundle.output.err == "\nError: file URL is outside sandbox root\n")

        let deniedRoots = try await shell.withCurrent {
            try await verify(
                artifact + ["--bundle", bundle.lastPathComponent, "--custom-trusted-root", outsideRoots.path],
                tty: false)
        }
        #expect(deniedRoots.status == ExitCode(1))
        #expect(deniedRoots.output.err == "error creating Sigstore verifier: error creating custom verifiers: "
            + "file URL is outside sandbox root\n")
    }

    /// When TUF can't deliver a trusted root, that verifier is left out as
    /// in gh 2.104.0: nothing stands in for the repository's trusted root.
    @Test func failsClosedWithoutTUF() async throws {
        let bundle = URL(fileURLWithPath: try AttestationFixtures.bundleFile()).resolvingSymlinksInPath()
        let root = bundle.deletingLastPathComponent()
        var environment = Environment()
        environment.workingDirectory = root.path
        environment.variables["XDG_CACHE_HOME"] = root.appendingPathComponent("cache").path
        // No allowed hosts: the sandbox refuses every TUF request.
        let shell = Shell(environment: environment, sandbox: .rooted(at: root))

        for repository in [TUFRepository.publicGood, .gitHub] {
            let host = URL(string: repository.baseURL)?.host ?? ""
            let error = await #expect(throws: AttestationError.self) {
                try await shell.withCurrent { _ = try await TUFTrustedRootSource().trustedRoot(repository) }
            }
            #expect(error?.message == "failed to create TUF client: host '\(host)' is not in the sandbox allowlist")
        }

        let run = try await shell.withCurrent {
            try await verify(
                ["post-1.12.0-macos.zip", "-R", "Cocoanetics/Post", "--bundle", bundle.lastPathComponent],
                tty: false, trustedRoots: TUFTrustedRootSource())
        }
        #expect(run.status == ExitCode(1))
        #expect(run.output.err
            == "error creating Sigstore verifier: no valid Sigstore verifiers could be initialized\n")
    }

    @Test func noPublicGoodRefusesPublicGoodBundles() async throws {
        let bundle = try AttestationFixtures.bundleFile()
        let run = try await verify(
            ["post-1.12.0-macos.zip", "-R", "Cocoanetics/Post", "--bundle", bundle, "--no-public-good"], tty: false)
        #expect(run.status == ExitCode(1))
        #expect(run.output.err == "\nError: failed to choose verifier based on provided bundle issuer: "
            + "detected public good instance but requested verification without public good instance\n")
    }

    @Test func certificateExtensionPolicy() async throws {
        let bundle = try AttestationFixtures.bundleFile()
        let ref = try await verify(
            ["post-1.12.0-macos.zip", "-R", "Cocoanetics/Post", "--bundle", bundle,
             "--source-ref", "refs/tags/v1.12.1"])
        #expect(ref.status == ExitCode(1))
        #expect(ref.output.err.hasSuffix("""
            ✗ Policy verification failed

            Error: expected SourceRepositoryRef to be refs/tags/v1.12.1, got refs/tags/v1.12.0

            """))
        let issuer = try await verify([
            "post-1.12.0-macos.zip", "-R", "Cocoanetics/Post", "--bundle", bundle,
            "--cert-oidc-issuer", "https://token.actions"
        ], tty: false)
        #expect(issuer.output.err == "\nError: expected Issuer to be https://token.actions, got "
            + "https://token.actions.githubusercontent.com\n")
        let digests = try await verify([
            "post-1.12.0-macos.zip", "-R", "Cocoanetics/Post", "--bundle", bundle, "--deny-self-hosted-runners",
            "--source-digest", "E357CCF2687716360C3201FE3270F77CE7093C27",
            "--signer-digest", "e357ccf2687716360c3201fe3270f77ce7093c27"
        ])
        #expect(digests.status == nil)
        #expect(digests.output.err.contains("- Action workflow Runner Environment must match : github-hosted\n"))
    }

    @Test func otherPredicateType() async throws {
        let bundle = try AttestationFixtures.bundleFile()
        let run = try await verify([
            "post-1.12.0-macos.zip", "-R", "Cocoanetics/Post", "--bundle", bundle,
            "--predicate-type", "https://example.com"
        ])
        #expect(run.status == ExitCode(1))
        #expect(run.output.err.hasSuffix("""
            no attestations found with predicate type: https://example.com

            Error: no attestations found with predicate type: https://example.com

            """))
    }

    @Test func flagErrors() async throws {
        let bundle = try AttestationFixtures.bundleFile()
        let cases: [([String], String)] = [
            (["a.zip", "--bundle", bundle], "at least one of the flags in the group [owner repo] is required"),
            (["a.zip", "-R", "o/r", "--owner", "o", "--bundle", bundle],
             "if any flags in the group [owner repo] are set none of the others can be; [owner repo] were all set"),
            (["a.zip", "-R", "Cocoanetics", "--bundle", bundle], "invalid value provided for repo: Cocoanetics"),
            (["a.zip", "-R", "o/r", "--limit", "0", "--bundle", bundle], "limit 0 not allowed, must be between 1 and "
                + "1000"),
            (["a.zip", "-R", "o/r", "--cert-identity-regex", "x", "--signer-repo", "a/b", "--bundle", bundle],
             "if any flags in the group [cert-identity cert-identity-regex signer-repo signer-workflow] are set "
                + "none of the others can be; [cert-identity-regex signer-repo] were all set"),
            (["-R", "o/r", "--bundle", bundle],
             "must specify file path or container image URI, as well as one of --owner or --repo"),
            (["a.zip", "-R", "o/r", "--format", "yaml", "--bundle", bundle],
             "invalid argument \"yaml\" for \"--format\" flag: valid values are {json}"),
            (["a.zip", "-R", "o/r", "--jq", ".", "--bundle", bundle], "cannot use `--jq` without specifying `--format "
                + "json`"),
            (["a.zip", "-R", "o/r", "-d", "md5", "--bundle", bundle],
             "invalid argument \"md5\" for \"-d, --digest-alg\" flag: valid values are {sha256|sha512}"),
            (["a.zip", "-R", "o/r", "--hostname", "example.com", "--bundle", bundle],
             "An unsupported host was detected. Note that gh attestation does not currently support GHES"),
            (["a.zip", "-R", "o/r", "--bundle", "nope.txt"],
             "\nError: bundle file extension not supported, must be json or jsonl"),
            (["a.zip", "-R", "o/r", "--bundle", "nope.json"],
             "\nError: could not load content from file path nope.json: open nope.json: no such file or directory")
        ]
        for (arguments, message) in cases {
            let run = try await verify(arguments, tty: false)
            #expect(run.status == ExitCode(1), "\(arguments)")
            #expect(run.output.err == message + "\n", "\(arguments)")
        }
    }

    @Test func missingArtifact() async throws {
        let bundle = try AttestationFixtures.bundleFile()
        let output = AttestationOutput()
        let status = try await AttestationVerify.parse(["nope.zip", "-R", "Cocoanetics/Post", "--bundle", bundle])
            .execute(
                logger: output.logger(tty: true), apiClient: { throw AttestationError("offline") },
                trustedRoots: RecordedTrustedRoots(), localTimeZone: AttestationFixtures.utcPlusOne)
        #expect(status == ExitCode(1))
        #expect(output.err.hasSuffix("""
            ✗ Loading digest for nope.zip failed

            Error: failed to open local artifact: open nope.zip: no such file or directory

            """))
    }

    @Test func digestsFiles() async throws {
        let path = try AttestationFixtures.temporaryFile("artifact.bin", Data("hello\n".utf8))
        let sha256 = try await DigestedArtifact.digestLocalFile(path, algorithm: "sha256")
        #expect(sha256.digest == "5891b5b522d5df086d0ff0b110fbd9d21bb4fc7163af34d08286a2e846f6be03")
        #expect(sha256.url == "file://\(path)")
        let fileURL = URL(fileURLWithPath: path).absoluteString
        let sha512 = try await DigestedArtifact.digestLocalFile(fileURL, algorithm: "sha512")
        #expect(sha512.digestWithAlgorithm.hasPrefix(
            "sha512:e7c22b994c59d9cf2b48e549b1e24666636045930d3da7c1acb299d1c3b7f931"))
    }
}
#endif
