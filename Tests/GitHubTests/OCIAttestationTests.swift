#if !os(Android)
import ArgumentParser
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import SigstoreKit
import SwiftPortsTestSupport
import Testing
@testable import GitHub
@testable import GhCommand

extension HTTPMockedNetworkTests {
    @Suite(.timeLimit(.minutes(1))) struct OCIAttestationTests {
        private func client() -> OCIRegistryClient {
            OCIRegistryClient(session: MockURLProtocol.session(), credentials: { _ in OCIRegistryCredential() })
        }

        private func api(_ output: AttestationOutput) -> AttestationAPIClient {
            AttestationAPIClient(
                api: APIClient(configuration: Configuration(host: "github.com", token: "unused-test-token"),
                               session: MockURLProtocol.session()),
                session: MockURLProtocol.session(), logger: output.logger(tty: true))
        }

        private func serve(
            _ fixture: RecordedOCIArtifact, requests: AttestationRequestLog,
            fallback: Bool = false, corruptLayer: Bool = false, empty: Bool = false
        ) throws {
            let referrerDigest = try fixture.referrerDigest, bundleDigest = try fixture.bundleDigest
            MockURLProtocol.handler = { request in
                let url = request.url!, path = url.path
                requests.append(url.absoluteString)
                var body = Data(), status = 200
                var mediaType = "application/vnd.oci.image.manifest.v1+json"
                if url.host == "api.github.com" {
                    let page = "{\"attestations\":[{\"initiator\":\"user\",\"bundle\":" + fixture.bundle + "}]}"
                    body = Data(page.utf8)
                } else if url.absoluteString.hasSuffix("/v2/") {
                    body = Data()
                } else if path.contains("/referrers/") {
                    status = fallback ? 404 : 200
                    body = Data((empty ? #"{"manifests":[]}"# : fixture.index).utf8)
                    mediaType = OCIRegistryClient.indexMediaType
                } else if path.hasSuffix("/manifests/" + fixture.digest.replacingOccurrences(of: ":", with: "-")) {
                    body = Data((empty ? #"{"manifests":[]}"# : fixture.index).utf8)
                    mediaType = OCIRegistryClient.indexMediaType
                } else if path.hasSuffix("/manifests/" + referrerDigest) {
                    body = Data(fixture.referrer.utf8)
                } else if path.hasSuffix("/blobs/" + bundleDigest) {
                    body = Data(fixture.bundle.utf8)
                    if corruptLayer { body[10] ^= 1 }
                } else if path.contains("/manifests/") {
                    body = Data(fixture.subject.utf8)
                } else {
                    throw AttestationError("unexpected registry request: \(url)")
                }
                return (HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1",
                                        headerFields: ["Content-Type": mediaType])!, body)
            }
        }

        @Test(arguments: [false, true])
        func verifiesRecordedOCIImageAndMatchesUpstreamJSON(_ fallback: Bool) async throws {
            let fixture = try RecordedOCIArtifact.load()
            let requests = AttestationRequestLog()
            try serve(fixture, requests: requests, fallback: fallback)
            let output = AttestationOutput()
            let status = try await AttestationVerify.parse([
                "oci://" + fixture.reference, "--owner", "github", "--bundle-from-oci", "--format", "json"
            ]).execute(logger: output.logger(tty: true), apiClient: { api(output) },
                       trustedRoots: RecordedTrustedRoots(), localTimeZone: AttestationFixtures.utcPlusOne,
                       registry: client())
            #expect(status == nil, "\(output.err)")
            #expect(output.err.contains("Loaded digest \(fixture.digest) for oci://\(fixture.reference)"))
            #expect(output.err.contains("Loaded 1 attestation from OCI registry"))
            #expect(output.err.contains("✓ Verification succeeded!"))
            let expected = try JSONValue.parse(FixtureLoader.data("attestation_oci_verify_format_json"))
            #expect(try JSONValue.parse(Data(output.out.utf8)) == expected)
            #expect(!requests.all.contains { $0.contains("api.github.com") })
            #expect(requests.all.contains { $0.contains("/manifests/sha256-") } == fallback)
        }

        @Test func defaultOCIFlowAndDownloadUseGitHub() async throws {
            let fixture = try RecordedOCIArtifact.load()
            let requests = AttestationRequestLog()
            try serve(fixture, requests: requests)
            let output = AttestationOutput()
            let status = try await AttestationVerify.parse([
                "oci://" + fixture.reference, "-R", "github/artifact-attestations-helm-charts"
            ]).execute(logger: output.logger(tty: true), apiClient: { api(output) },
                       trustedRoots: RecordedTrustedRoots(), localTimeZone: AttestationFixtures.utcPlusOne,
                       registry: client())
            #expect(status == nil, "\(output.err)")
            #expect(output.err.contains("Loaded 1 attestation from GitHub API"))
            let endpoint = "/repos/github/artifact-attestations-helm-charts/attestations/" + fixture.digest
            #expect(requests.all.contains { $0.contains(endpoint) })
            #expect(!requests.all.contains { $0.contains("/referrers/") })

            let directory = ScopedTemporaryDirectory(name: "oci-download-\(UUID().uuidString)")
            let download = try await AttestationDownload.parse([
                "oci://" + fixture.reference, "--owner", "github"
            ]).execute(logger: output.logger(tty: true), apiClient: { api(output) }, directory: directory.url,
                       registry: client())
            #expect(download == nil, "\(output.err)")
            #if os(Windows)
            let name = fixture.digest.replacingOccurrences(of: ":", with: "-") + ".jsonl"
            #else
            let name = fixture.digest + ".jsonl"
            #endif
            let saved = try Data(contentsOf: directory.url.appendingPathComponent(name))
            let expected = try SigstoreBundle(json: Data(fixture.bundle.utf8)).protoJSON()
            #expect(String(decoding: saved, as: UTF8.self) == JSONText.htmlEscaped(expected) + "\n")
            #expect(requests.all.contains { $0.contains("/orgs/github/attestations/" + fixture.digest) })
        }

        @Test func localBundleForOCIStillResolvesRegistryDigest() async throws {
            let fixture = try RecordedOCIArtifact.load()
            let requests = AttestationRequestLog()
            try serve(fixture, requests: requests)
            let directory = ScopedTemporaryDirectory(name: "oci-local-bundle-\(UUID().uuidString)")
            let bundle = directory.url.appendingPathComponent("bundle.json")
            try Data(fixture.bundle.utf8).write(to: bundle)
            let output = AttestationOutput()
            let status = try await AttestationVerify.parse([
                "oci://" + fixture.reference, "--owner", "github", "--bundle", bundle.path
            ]).execute(logger: output.logger(tty: true),
                       apiClient: { throw AttestationError("local bundles do not require GitHub auth") },
                       trustedRoots: RecordedTrustedRoots(), localTimeZone: AttestationFixtures.utcPlusOne,
                       registry: client())
            #expect(status == nil, "\(output.err)")
            #expect(requests.all.count == 2)
        }

        @Test(arguments: ["wrong-owner", "wrong-workflow", "wrong-digest", "corrupt-layer", "empty-registry"])
        func rejectsInvalidOCIProvenance(_ failure: String) async throws {
            let fixture = try RecordedOCIArtifact.load()
            try serve(fixture, requests: AttestationRequestLog(),
                      corruptLayer: failure == "corrupt-layer", empty: failure == "empty-registry")
            var args = ["oci://" + fixture.reference, "--owner", failure == "wrong-owner" ? "other" : "github",
                        "--bundle-from-oci"]
            if failure == "wrong-workflow" { args += ["--signer-workflow", "github/policy-controller/other.yml"] }
            if failure == "wrong-digest" {
                args[0] = "oci://ghcr.io/github/policy-controller@sha256:" + String(repeating: "a", count: 64)
            }
            let output = AttestationOutput()
            let status = try await AttestationVerify.parse(args).execute(
                logger: output.logger(tty: true), apiClient: { api(output) }, trustedRoots: RecordedTrustedRoots(),
                localTimeZone: AttestationFixtures.utcPlusOne, registry: client())
            #expect(status == ExitCode(1))
            #expect(!output.err.contains("✓ Verification succeeded!"))
            if failure == "empty-registry" {
                #expect(output.err.hasSuffix("Error: no attestations found in the OCI registry. Retry the command "
                    + "without the --bundle-from-oci flag to check GitHub for the attestation\n"))
            }
        }

        @Test(arguments: ["dsse", "proof"])
        func rejectsTamperedRegistryBundles(_ field: String) async throws {
            let original = try RecordedOCIArtifact.load()
            let path: [Any] = field == "dsse" ? ["dsseEnvelope", "signatures", 0, "sig"]
                : ["verificationMaterial", "tlogEntries", 0, "inclusionProof", "hashes", 0]
            let object = try JSONSerialization.jsonObject(with: Data(original.bundle.utf8))
            let altered = JSONEdit.update(object, at: path) {
                JSONEdit.flipBit($0, byte: 0)
            }
            let bundle = try JSONSerialization.data(withJSONObject: altered, options: [.sortedKeys])
            let fixture = try original.replacingBundle(String(decoding: bundle, as: UTF8.self))
            try serve(fixture, requests: AttestationRequestLog())
            let output = AttestationOutput()
            let status = try await AttestationVerify.parse([
                "oci://" + fixture.reference, "--owner", "github", "--bundle-from-oci"
            ]).execute(logger: output.logger(tty: true), apiClient: { api(output) },
                       trustedRoots: RecordedTrustedRoots(), localTimeZone: AttestationFixtures.utcPlusOne,
                       registry: client())
            #expect(status == ExitCode(1))
            #expect(output.err.contains("✗ Sigstore verification failed"))
        }

        @Test(arguments: [
            (["file", "--bundle-from-oci"], "bundle-from-oci flag can only be used with OCI artifact paths\n"),
            (["oci://example/image", "--bundle-from-oci", "--bundle", "bundle.json"],
             "bundle-from-oci flag cannot be used with bundle-path flag\n")
        ])
        func validatesOCIFlags(_ args: [String], _ error: String) async throws {
            let output = AttestationOutput()
            let status = try await AttestationVerify.parse(args + ["--owner", "github"]).execute(
                logger: output.logger(tty: true), apiClient: { api(output) }, trustedRoots: RecordedTrustedRoots(),
                localTimeZone: AttestationFixtures.utcPlusOne)
            #expect(status == ExitCode(1))
            #expect(output.err == error)
            #expect(throws: Error.self) {
                try AttestationDownload.parse(["oci://example/image", "--owner", "github", "--bundle-from-oci"])
            }
        }
    }
}
#endif
