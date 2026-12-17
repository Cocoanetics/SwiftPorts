import Foundation
import Testing
@testable import SigstoreKit

/// RFC 3161 verification against GitHub's timestamp authority, using the
/// GitHub-signed release bundle from gh's own test data
/// (`pkg/cmd/attestation/test/data/github_release_bundle.json`).
@Suite struct TimestampAuthorityTests {
    private func releaseBundle() throws -> SigstoreBundle {
        try SigstoreBundle(json: SigstoreFixtures.data("github_release_bundle.json"))
    }

    private func verify(_ token: Data, signature: Data) async throws -> Date {
        var errors: [String] = []
        for authority in try SigstoreFixtures.gitHubTrustedRoot().timestampingAuthorities {
            do {
                return try await authority.verify(token, signature: signature)
            } catch {
                errors.append(String(describing: error))
            }
        }
        throw SigstoreError(errors.joined(separator: "\n"))
    }

    @Test func verifiesGitHubTimestamp() async throws {
        let bundle = try releaseBundle()
        let token = try #require(bundle.signedTimestamps.first)
        let time = try await verify(token, signature: bundle.signatureBytes)
        // Signed during the validity window of one of GitHub's TSAs.
        #expect(time > Date(timeIntervalSince1970: 1_700_000_000))
        #expect(time < Date(timeIntervalSince1970: 1_800_000_000))
    }

    @Test func rejectsTimestampOverOtherSignature() async throws {
        let bundle = try releaseBundle()
        let token = try #require(bundle.signedTimestamps.first)
        var signature = bundle.signatureBytes
        signature[0] ^= 0x01
        await #expect(throws: SigstoreError.self) { _ = try await verify(token, signature: signature) }
    }

    @Test func rejectsTamperedToken() async throws {
        let bundle = try releaseBundle()
        var token = try #require(bundle.signedTimestamps.first)
        token[token.count - 5] ^= 0x01
        await #expect(throws: SigstoreError.self) { _ = try await verify(token, signature: bundle.signatureBytes) }
    }

    @Test func publicGoodTrustedRootCannotVerifyIt() async throws {
        let bundle = try releaseBundle()
        let token = try #require(bundle.signedTimestamps.first)
        for authority in try SigstoreFixtures.publicGoodTrustedRoot().timestampingAuthorities {
            await #expect(throws: SigstoreError.self) {
                _ = try await authority.verify(token, signature: bundle.signatureBytes)
            }
        }
    }
}
