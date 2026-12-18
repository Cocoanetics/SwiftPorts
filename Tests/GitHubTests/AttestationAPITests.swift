#if !os(Android)  // command tests depend on ArgumentParser
import ArgumentParser
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import SigstoreKit
import Testing
@testable import GitHub
@testable import GhCommand

/// `gh attestation verify` / `download` against a fake attestations API
/// serving the recorded Post v1.12.0 response, whose bundle is fetched
/// from its (snappy-compressed) `bundle_url`.
extension HTTPMockedNetworkTests {
    @Suite struct AttestationAPITests {
        private static let pageURL = "https://api.github.com/repos/Cocoanetics/Post/attestations/sha256:"
            + AttestationFixtures.postDigest
            + "?per_page=30&predicate_type=https%3A%2F%2Fslsa.dev%2Fprovenance%2Fv1"

        private func serve(_ requests: AttestationRequestLog) throws {
            let page = try FixtureLoader.data("attestations_post_v1_12_0")
            let snappy = try AttestationFixtures.snappyBundle()
            MockURLProtocol.handler = { request in
                let url = request.url!.absoluteString
                requests.append(url)
                func respond(_ status: Int, _ body: Data) -> (HTTPURLResponse, Data) {
                    (HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1",
                                     headerFields: ["Content-Type": "application/json"])!, body)
                }
                if request.url?.host == "tmaproduction.blob.core.windows.net" {
                    return respond(200, snappy)
                }
                if url.contains("/attestations/sha256:\(AttestationFixtures.postDigest)") {
                    return respond(200, page)
                }
                return respond(404, Data(#"{"message":"Not Found","status":"404"}"#.utf8))
            }
        }

        private func client(_ output: AttestationOutput, tty: Bool) -> AttestationAPIClient {
            AttestationAPIClient(
                api: APIClient(
                    configuration: Configuration(host: "github.com", token: "test"),
                    session: MockURLProtocol.session()),
                session: MockURLProtocol.session(),
                logger: output.logger(tty: tty))
        }

        @Test func verifiesFromAPI() async throws {
            let requests = AttestationRequestLog()
            try serve(requests)
            let output = AttestationOutput()
            let api = client(output, tty: true)
            let status = try await AttestationVerify.parse(["post-1.12.0-macos.zip", "-R", "Cocoanetics/Post"]).execute(
                logger: output.logger(tty: true), apiClient: { api }, trustedRoots: RecordedTrustedRoots(),
                localTimeZone: AttestationFixtures.utcPlusOne, digest: AttestationFixtures.digest())
            #expect(status == nil)
            #expect(output.err.contains("Loaded 1 attestation from GitHub API\n"))
            #expect(output.err.contains("✓ Verification succeeded!"))
            #expect(requests.all.first == Self.pageURL)
            #expect(requests.all.count == 2)
            #expect(requests.all.last?.hasPrefix("https://tmaproduction.blob.core.windows.net/attestations/") == true)
        }

        /// API attestations print with the bundle only, like upstream,
        /// which drops `bundle_url` and `initiator` once it has the bundle.
        @Test func formatJSONFromAPI() async throws {
            try serve(AttestationRequestLog())
            let output = AttestationOutput()
            let api = client(output, tty: false)
            let status = try await AttestationVerify.parse(
                ["post-1.12.0-macos.zip", "--owner", "Cocoanetics", "--format", "json"]
            ).execute(
                logger: output.logger(tty: false), apiClient: { api }, trustedRoots: RecordedTrustedRoots(),
                localTimeZone: AttestationFixtures.utcPlusOne, digest: AttestationFixtures.digest())
            // `--owner` asks `/orgs/Cocoanetics/…`, which the fake API answers too.
            #expect(status == nil)
            let bundle = try AttestationFixtures.upstreamBundleLine()
            #expect(output.out.hasPrefix("[{\"attestation\":{\"bundle\":" + bundle
                + ",\"bundle_url\":\"\",\"initiator\":\"\"},\"verificationResult\":{"))
        }

        /// The zip with one byte changed: GitHub has no attestations for
        /// that digest and answers 404.
        @Test func alteredArtifactHasNoAttestations() async throws {
            try serve(AttestationRequestLog())
            let output = AttestationOutput()
            let api = client(output, tty: true)
            let status = try await AttestationVerify.parse(["post-altered.zip", "-R", "Cocoanetics/Post"]).execute(
                logger: output.logger(tty: true), apiClient: { api }, trustedRoots: RecordedTrustedRoots(),
                localTimeZone: AttestationFixtures.utcPlusOne,
                digest: AttestationFixtures.digest(AttestationFixtures.alteredDigest))
            #expect(status == ExitCode(1))
            #expect(output.err.hasSuffix("""
                ✗ Loading attestations from GitHub API failed

                Error: HTTP 404: Not Found (https://api.github.com/repos/Cocoanetics/Post/attestations/sha256:\
                \(AttestationFixtures.alteredDigest)?per_page=30&predicate_type=\
                https%3A%2F%2Fslsa.dev%2Fprovenance%2Fv1)

                """))
        }

        @Test func pagesAndFiltersByInitiator() async throws {
            let page = try FixtureLoader.data("attestations_post_v1_12_0")
            let requests = AttestationRequestLog()
            let empty = Data(#"{"attestations":[]}"#.utf8)
            MockURLProtocol.handler = { request in
                requests.append(request.url!.absoluteString)
                let isSecond = request.url!.absoluteString.contains("page=2")
                let headers = isSecond ? ["Content-Type": "application/json"] : [
                    "Content-Type": "application/json",
                    "Link": "<https://api.github.com/repositories/1/attestations/x?page=2>; rel=\"next\""
                ]
                let response = HTTPURLResponse(
                    url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: headers)!
                return (response, isSecond ? page : empty)
            }
            let output = AttestationOutput()
            let api = client(output, tty: false)
            var params = AttestationAPIClient.FetchParams(digest: "sha256:" + AttestationFixtures.postDigest, limit: 30)
            params.repo = "Cocoanetics/Post"
            params.initiator = "github"
            await #expect(throws: AttestationError.noAttestationsFound) { _ = try await api.attestations(params) }
            #expect(requests.all.count == 2)
        }

        @Test func downloadWritesJSONLines() async throws {
            try serve(AttestationRequestLog())
            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("attestation-download-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: directory) }
            let output = AttestationOutput()
            let api = client(output, tty: false)
            let command = try AttestationDownload.parse(["post-1.12.0-macos.zip", "-R", "Cocoanetics/Post"])
            let status = try await command.execute(
                logger: output.logger(tty: false), apiClient: { api }, directory: directory,
                digest: AttestationFixtures.digest())
            #expect(status == nil)
            #if os(Windows)
            let name = "sha256-\(AttestationFixtures.postDigest).jsonl"
            #else
            let name = "sha256:\(AttestationFixtures.postDigest).jsonl"
            #endif
            #expect(output.out == """
                Wrote attestations to file \(name).
                Any previous content has been overwritten

                The trusted metadata is now available at \(name)

                """)
            let written = try String(contentsOf: directory.appendingPathComponent(name), encoding: .utf8)
            #expect(written == (try AttestationFixtures.upstreamBundleLine()) + "\n")

            // The downloaded file verifies offline.
            let verifyOutput = AttestationOutput()
            let verified = try await AttestationVerify.parse([
                "post-1.12.0-macos.zip", "-R", "Cocoanetics/Post",
                "--bundle", directory.appendingPathComponent(name).path
            ]).execute(
                logger: verifyOutput.logger(tty: false), apiClient: { api }, trustedRoots: RecordedTrustedRoots(),
                localTimeZone: AttestationFixtures.utcPlusOne, digest: AttestationFixtures.digest())
            #expect(verified == nil)
        }

        @Test func downloadReportsAPIErrors() async throws {
            try serve(AttestationRequestLog())
            let output = AttestationOutput()
            let api = client(output, tty: false)
            let status = try await AttestationDownload.parse(["post-altered.zip", "--owner", "Cocoanetics"]).execute(
                logger: output.logger(tty: false), apiClient: { api },
                directory: FileManager.default.temporaryDirectory,
                digest: AttestationFixtures.digest(AttestationFixtures.alteredDigest))
            #expect(status == ExitCode(1))
            #expect(output.err == "Failed to download the artifact's bundle(s): failed to fetch attestations: "
                + "HTTP 404: Not Found (https://api.github.com/orgs/Cocoanetics/attestations/sha256:"
                + "\(AttestationFixtures.alteredDigest)?per_page=30)\n")
        }
    }
}
#endif
