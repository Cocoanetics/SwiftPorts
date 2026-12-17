#if !os(Android)  // command tests depend on ArgumentParser
import Foundation
import Testing
@testable import GhCommand

/// Opt-in: `gh attestation verify` for Post v1.12.0 against the real
/// attestations API and the live TUF repositories. The attestations API
/// needs a token, so this is skipped without `GH_TOKEN` / `GITHUB_TOKEN`:
///
///     GH_TOKEN=… swift test --filter AttestationLiveTests
@Suite(
    .tags(.live),
    .disabled(
        if: ProcessInfo.processInfo.environment["GH_TOKEN"] == nil
            && ProcessInfo.processInfo.environment["GITHUB_TOKEN"] == nil,
        "Set GH_TOKEN or GITHUB_TOKEN to verify against the live attestations API.")
)
struct AttestationLiveTests {
    @Test func verifiesPostReleaseFromGitHub() async throws {
        let output = AttestationOutput()
        let logger = output.logger(tty: false)
        let status = try await AttestationVerify.parse(
            ["post-1.12.0-macos.zip", "-R", "Cocoanetics/Post", "--format", "json"]
        ).execute(
            logger: logger,
            apiClient: { try await AttestationAPIClient.live(logger: logger, host: nil) },
            trustedRoots: TUFTrustedRootSource(logger: logger),
            localTimeZone: .current,
            digest: AttestationFixtures.digest())
        #expect(status == nil, "\(output.err)")
        #expect(output.out.contains(
            "\"buildSignerURI\":\"https://github.com/Cocoanetics/Post/.github/workflows/"
                + "release-binaries.yml@refs/tags/v1.12.0\""))
    }
}
#endif
