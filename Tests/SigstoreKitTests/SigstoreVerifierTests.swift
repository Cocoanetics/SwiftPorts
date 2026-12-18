import Foundation
import Testing
@testable import SigstoreKit

/// Post v1.12.0's real attestation, verified offline against the recorded
/// Sigstore Public Good trusted root with gh's Public Good policy.
@Suite struct SigstoreVerifierTests {
    private func verifier() throws -> SigstoreVerifier {
        try SigstoreVerifier(trustedRoot: SigstoreFixtures.publicGoodTrustedRoot(), configuration: .publicGood)
    }

    private func failure(
        _ bundle: SigstoreBundle, policy: VerificationPolicy? = nil
    ) async throws -> String {
        do {
            _ = try await verifier().verify(bundle, policy: policy ?? SigstoreFixtures.postPolicy())
        } catch let error as SigstoreError {
            return error.message
        }
        Issue.record("verification unexpectedly succeeded")
        return ""
    }

    @Test func verifiesPostRelease() async throws {
        let result = try await verifier().verify(SigstoreFixtures.postBundle(), policy: SigstoreFixtures.postPolicy())
        let certificate = try #require(result.certificate)
        #expect(certificate.certificateIssuer == "CN=sigstore-intermediate,O=sigstore.dev")
        #expect(certificate.subjectAlternativeName
            == "https://github.com/Cocoanetics/Post/.github/workflows/release-binaries.yml@refs/tags/v1.12.0")
        #expect(certificate.extensions.issuer == "https://token.actions.githubusercontent.com")
        #expect(certificate.extensions.sourceRepositoryURI == "https://github.com/Cocoanetics/Post")
        #expect(certificate.extensions.sourceRepositoryOwnerURI == "https://github.com/Cocoanetics")
        #expect(certificate.extensions.runnerEnvironment == "github-hosted")
        #expect(result.verifiedTimestamps == [VerifiedTimestamp(
            type: "Tlog", uri: "https://rekor.sigstore.dev",
            timestamp: Date(timeIntervalSince1970: 1_797_500_916))])
        #expect(result.statement?.predicateType == "https://slsa.dev/provenance/v1")
        #expect(result.statement?.subject.first?.digest["sha256"] == SigstoreFixtures.postDigestHex)
    }

    /// `--format json`'s `verificationResult` as gh 2.104.0 printed it in
    /// a UTC+1 time zone.
    @Test func resultJSONMatchesUpstream() async throws {
        let result = try await verifier().verify(SigstoreFixtures.postBundle(), policy: SigstoreFixtures.postPolicy())
        let upstream = try SigstoreFixtures.data("upstream/post-verification-result.json")
        let json = result.json(localTimeZone: TimeZone(secondsFromGMT: 3600)!)
        #expect(json == String(decoding: upstream, as: UTF8.self))
    }

    @Test func rejectsOtherArtifactDigest() async throws {
        var digest = SigstoreFixtures.postDigest
        digest[0] ^= 0x01
        let message = try await failure(
            SigstoreFixtures.postBundle(), policy: SigstoreFixtures.postPolicy(digest: digest))
        #expect(message.contains("provided artifact digest does not match any digest in statement"))
    }

    @Test func rejectsOtherRepository() async throws {
        let identity = try SigstoreFixtures.postIdentity(sanRegex: #"(?i)^https://github\.com/Cocoanetics/SwiftText/"#)
        let message = try await failure(
            SigstoreFixtures.postBundle(), policy: SigstoreFixtures.postPolicy(identity: identity))
        #expect(message.contains("failed to verify certificate identity"))
        #expect(message.contains("expected SAN value to match regex"))
    }

    @Test func rejectsOtherSignerWorkflow() async throws {
        let identity = try SigstoreFixtures.postIdentity(
            sanRegex: #"^https://github\.com/Cocoanetics/Post/\.github/workflows/other\.yml"#
                + #"(@(refs/.*|[0-9a-fA-F]+))?$"#)
        let message = try await failure(
            SigstoreFixtures.postBundle(), policy: SigstoreFixtures.postPolicy(identity: identity))
        #expect(message.contains("expected SAN value to match regex"))
    }

    private static var proof: [Any] { ["verificationMaterial", "tlogEntries", 0, "inclusionProof"] }

    @Test func rejectsAlteredDSSESignature() async throws {
        let bundle = try SigstoreFixtures.tamperedPostBundle(at: ["dsseEnvelope", "signatures", 0, "sig"]) {
            JSONEdit.flipBit($0, byte: -1)
        }
        let message = try await failure(bundle)
        #expect(message.contains("transparency log signature does not match"))
    }

    @Test func rejectsAlteredPayload() async throws {
        let bundle = try SigstoreFixtures.tamperedPostBundle(at: ["dsseEnvelope", "payload"]) { value in
            guard let text = value as? String, let payload = Data(base64Encoded: text) else { return value }
            let edited = String(decoding: payload, as: UTF8.self)
                .replacingOccurrences(of: SigstoreFixtures.postDigestHex, with: String(repeating: "0", count: 64))
            return Data(edited.utf8).base64EncodedString()
        }
        let message = try await failure(bundle)
        #expect(message.contains("payload hash"))
    }

    @Test func rejectsAlteredInclusionProof() async throws {
        let bundle = try SigstoreFixtures.tamperedPostBundle(at: Self.proof + ["hashes", 0]) {
            JSONEdit.flipBit($0, byte: 0)
        }
        let message = try await failure(bundle)
        #expect(message.contains("failed to verify log inclusion"))
        #expect(message.contains("does not match expected root"))
    }

    @Test func rejectsAlteredCheckpoint() async throws {
        let bundle = try SigstoreFixtures.tamperedPostBundle(at: Self.proof + ["checkpoint", "envelope"]) { value in
            (value as? String)?.replacingOccurrences(of: "\n100278601\n", with: "\n100278602\n") ?? value
        }
        let message = try await failure(bundle)
        #expect(message.contains("signature on checkpoint did not verify"))
    }

    @Test func rejectsAlteredSignedEntryTimestamp() async throws {
        let path: [Any] = ["verificationMaterial", "tlogEntries", 0, "inclusionPromise", "signedEntryTimestamp"]
        let bundle = try SigstoreFixtures.tamperedPostBundle(at: path) { JSONEdit.flipBit($0, byte: -1) }
        let message = try await failure(bundle)
        #expect(message.contains("not enough verified log entries from transparency log: 0 < 1"))
    }

    /// GitHub's trusted root has no Rekor logs or CT logs for a Public Good
    /// certificate, and none of its CAs issued it.
    @Test func rejectsUnrelatedTrustedRoot() async throws {
        let github = try SigstoreVerifier(trustedRoot: SigstoreFixtures.gitHubTrustedRoot(), configuration: .gitHub)
        await #expect(throws: SigstoreError.self) {
            _ = try await github.verify(SigstoreFixtures.postBundle(), policy: SigstoreFixtures.postPolicy())
        }
    }

    @Test func extractsEmbeddedSCTs() throws {
        let der = try #require(SigstoreFixtures.postBundle().verificationMaterial?.leafCertificateBytes)
        let leaf = try ParsedCertificate(der: der)
        let timestamps = try SignedCertificateTimestamps.parse(leaf)
        #expect(timestamps.count == 1)
        let root = try SigstoreFixtures.publicGoodTrustedRoot()
        #expect(root.ctLogs[timestamps[0].logID.hexString]?.baseURL == "https://ctfe.sigstore.dev/2022")
    }
}
