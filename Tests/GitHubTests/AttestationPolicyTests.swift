#if !os(Android)  // command tests depend on ArgumentParser
import Foundation
import SigstoreKit
import Testing
@testable import GhCommand

/// The verification policy `gh attestation verify` derives from its
/// flags (cli/cli `pkg/cmd/attestation/verify/policy.go`), and the bits
/// of plumbing around it.
@Suite struct AttestationPolicyTests {
    private func criteria(_ edit: (inout EnforcementCriteria.Options) -> Void) throws -> EnforcementCriteria {
        var options = EnforcementCriteria.Options()
        edit(&options)
        return try EnforcementCriteria(options)
    }

    @Test func repository() throws {
        let policy = try criteria { $0.repo = "Cocoanetics/Post" }
        #expect(policy.sanRegex == #"(?i)^https://github\.com/Cocoanetics/Post/"#)
        #expect(policy.certificate.sourceRepositoryURI == "https://github.com/Cocoanetics/Post")
        #expect(policy.certificate.sourceRepositoryOwnerURI == "https://github.com/Cocoanetics")
        #expect(policy.certificate.issuer == "https://token.actions.githubusercontent.com")
        #expect(policy.predicateType == "https://slsa.dev/provenance/v1")
        #expect(policy.certificate.runnerEnvironment.isEmpty)
        try policy.validate()
    }

    @Test func owner() throws {
        let policy = try criteria { $0.owner = "Cocoanetics" }
        #expect(policy.sanRegex == #"(?i)^https://github\.com/Cocoanetics/"#)
        #expect(policy.certificate.sourceRepositoryURI.isEmpty)
        #expect(policy.policyInformation() == """
            - Predicate type must match:................ https://slsa.dev/provenance/v1
            - Source Repository Owner URI must match:... https://github.com/Cocoanetics
            - Subject Alternative Name must match regex: (?i)^https://github\\.com/Cocoanetics/
            - OIDC Issuer must match:................... https://token.actions.githubusercontent.com

            """)
    }

    /// The pin is anchored at both ends: `release.yml.attacker.yml` and a
    /// second ref after a pinned one don't match.
    @Test func signerWorkflow() throws {
        let unpinned = try criteria {
            $0.repo = "Cocoanetics/Post"
            $0.signerWorkflow = "Cocoanetics/Post/.github/workflows/release-binaries.yml"
        }
        #expect(unpinned.sanRegex
            == #"^https://github\.com/Cocoanetics/Post/\.github/workflows/"#
                + #"release-binaries\.yml(@(refs/.*|[0-9a-fA-F]+))?$"#)
        let base = "https://github.com/Cocoanetics/Post/.github/workflows/release-binaries.yml"
        #expect(EnforcementCriteria.matches(unpinned.sanRegex, base + "@refs/tags/v1.12.0"))
        #expect(!EnforcementCriteria.matches(unpinned.sanRegex, base + ".attacker.yml@refs/heads/main"))

        let pinned = try criteria {
            $0.owner = "Cocoanetics"
            $0.signerWorkflow = "github.com/Cocoanetics/Post/.github/workflows/release-binaries.yml@refs/heads/main"
        }
        #expect(pinned.sanRegex
            == #"^https://github\.com/Cocoanetics/Post/\.github/workflows/release-binaries\.yml@refs/heads/main$"#)
        #expect(!EnforcementCriteria.matches(pinned.sanRegex, base + "@refs/heads/main@refs/heads/attacker"))

        #expect(throws: AttestationError.self) {
            try EnforcementCriteria.signerWorkflowRegex(hostname: "", signerWorkflow: "o/r/.github/workflows/w.yml")
        }
    }

    @Test func identityFlagsTakePrecedence() throws {
        let signerRepo = try criteria {
            $0.repo = "Cocoanetics/Post"
            $0.signerRepo = "actions/reusable"
        }
        #expect(signerRepo.sanRegex == #"(?i)^https://github\.com/actions/reusable/"#)
        let san = try criteria {
            $0.owner = "Cocoanetics"
            $0.san = "https://example.com/workflow"
            $0.signerRepo = "ignored/repo"
        }
        #expect(san.san == "https://example.com/workflow")
        #expect(san.sanRegex.isEmpty)
        #expect(san.policyInformation().contains("- Subject Alternative Name must match:"))
    }

    @Test func runnerEnvironmentAndDigests() throws {
        let policy = try criteria {
            $0.repo = "Cocoanetics/Post"
            $0.denySelfHostedRunner = true
            $0.signerDigest = "abc"
            $0.sourceDigest = "def"
            $0.sourceRef = "refs/heads/main"
        }
        #expect(policy.certificate.runnerEnvironment == "github-hosted")
        let identity = try policy.certificateIdentity()
        #expect(identity.extensions.runnerEnvironment == "github-hosted")
        #expect(identity.issuer.regexp == ".*")
        #expect(policy.policyInformation().contains("- Build signer digest must match"))
        #expect(policy.policyInformation().contains("- Source repo digest digest must match"))
        #expect(policy.policyInformation().contains("- Source repo ref must match"))
    }

    @Test func extensionComparison() throws {
        let policy = try criteria { $0.repo = "Cocoanetics/Post" }
        var given = FulcioExtensions()
        given.sourceRepositoryOwnerURI = "https://github.com/cocoanetics"
        given.sourceRepositoryURI = "https://github.com/COCOANETICS/post"
        given.issuer = "https://token.actions.githubusercontent.com"
        try policy.verifyExtensions(of: given)

        given.issuer = "https://token.actions.githubusercontent.com/enterprise"
        #expect(throws: AttestationError(
            "expected Issuer to be https://token.actions.githubusercontent.com, got "
                + "https://token.actions.githubusercontent.com/enterprise -- if you have a custom OIDC issuer policy "
                + "for your enterprise, use the --cert-oidc-issuer flag with your expected issuer")
        ) { try policy.verifyExtensions(of: given) }
    }

    @Test func attestationDetail() {
        let detail = AttestationVerify.attestationDetail(
            "https://github.com/Cocoanetics/Post/.github/workflows/release-binaries.yml@refs/tags/v1.12.0")
        #expect(detail?.repository == "Cocoanetics/Post")
        #expect(detail?.workflow == ".github/workflows/release-binaries.yml@refs/tags/v1.12.0")
        #expect(AttestationVerify.attestationDetail("https://gitlab.com/a/b/c") == nil)
    }

    @Test func hosts() {
        #expect(AttestationHost.unsupportedReason("github.com") == nil)
        #expect(AttestationHost.unsupportedReason("api.github.com") == nil)
        #expect(AttestationHost.unsupportedReason("github.example.com")?.hasSuffix("support GHES") == true)
        #expect(AttestationHost.unsupportedReason("octo.ghe.com") != nil)
    }

    @Test func snappy() throws {
        let decoded = try Snappy.decode(AttestationFixtures.snappyBundle())
        #expect(try SigstoreBundle(json: decoded) == SigstoreBundle(json: AttestationFixtures.bundleJSON()))
        var truncated = try AttestationFixtures.snappyBundle()
        truncated.removeLast(10)
        #expect(throws: Snappy.CorruptInput.self) { try Snappy.decode(truncated) }
        // A copy reaching back before the start of the output.
        #expect(throws: Snappy.CorruptInput.self) { try Snappy.decode(Data([0x08, 0x05, 0x00])) }
    }

    @Test func goPaths() {
        #expect(GoPath.clean("./a//b/../c/") == "a/c")
        #expect(GoPath.clean("/../x") == "/x")
        #expect(GoPath.clean("") == ".")
        #expect(GoPath.clean("../../y") == "../../y")
        #expect(GoPath.ext("dir.d/bundle.jsonl") == ".jsonl")
        #expect(GoPath.ext("noext") == "")
    }

    @Test func urlEscaping() {
        #expect(AttestationAPIClient.queryEscape("https://slsa.dev/provenance/v1")
            == "https%3A%2F%2Fslsa.dev%2Fprovenance%2Fv1")
        #expect(AttestationAPIClient.queryEscape("a b") == "a+b")
        #expect(AttestationAPIClient.pathEscape("sha256:abc") == "sha256:abc")
        #expect(AttestationAPIClient.pathEscape("a/b;c") == "a%2Fb%3Bc")
    }
}
#endif
