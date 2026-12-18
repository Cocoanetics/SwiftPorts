#if !os(Android)
import ArgumentParser
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import GzipKit
import SigstoreKit
import Testing
#if os(macOS) || os(Linux) || os(Windows)
import ZstdKit
#endif
@testable import GhCommand

extension HTTPMockedNetworkTests {
    @Suite(.timeLimit(.minutes(1))) struct OCIRegistryTests {
        private func client(_ credential: OCIRegistryCredential = OCIRegistryCredential()) -> OCIRegistryClient {
            OCIRegistryClient(session: MockURLProtocol.session(), credentials: { _ in credential })
        }

        private static func response(
            _ request: URLRequest, _ status: Int = 200, _ body: Data = Data(), _ headers: [String: String] = [:]
        ) -> (HTTPURLResponse, Data) {
            (HTTPURLResponse(url: request.url!, statusCode: status,
                             httpVersion: "HTTP/1.1", headerFields: headers)!, body)
        }

        @Test func hashesManifestBytesAndIgnoresFileAlgorithm() async throws {
            let manifest = Data(#"{"schemaVersion":2,"manifests":[]}"#.utf8)
            let expected = try OCIRegistryClient.hash(manifest, algorithm: "sha256")
            let requests = AttestationRequestLog()
            MockURLProtocol.handler = { request in
                requests.append(request.url!.absoluteString)
                if request.url!.absoluteString.hasSuffix("/v2/") { return Self.response(request) }
                #expect(request.value(forHTTPHeaderField: "Accept")?.contains("image.index.v1+json") == true)
                return Self.response(request, 200, manifest, ["Docker-Content-Digest": "sha256:untrusted"])
            }
            let artifact = try await DigestedArtifact.digest("oci://ghcr.io/org/image:tag", algorithm: "sha512",
                                                            registry: client())
            #expect(artifact.digestWithAlgorithm == expected)
            #expect(artifact.url == "oci://ghcr.io/org/image:tag")
            #expect(requests.all == ["https://ghcr.io/v2/", "https://ghcr.io/v2/org/image/manifests/tag"])
        }

        @Test func digestPinnedImageMustMatchManifest() async throws {
            let manifest = Data(#"{"schemaVersion":2}"#.utf8)
            let digest = try OCIRegistryClient.hash(manifest, algorithm: "sha512")
            MockURLProtocol.handler = { request in
                Self.response(request, 200, request.url!.absoluteString.hasSuffix("/v2/") ? Data() : manifest)
            }
            #expect(try await client().digest("registry.example/image@" + digest).digestWithAlgorithm == digest)
            await #expect(throws: AttestationError.self) {
                try await client().digest("registry.example/image@sha256:" + String(repeating: "a", count: 64))
            }
        }

        @Test func bearerExchangeAndRefresh() async throws {
            let requests = AttestationRequestLog()
            let challenge = #"Bearer realm="https://auth.example/token",service="registry.example""#
            MockURLProtocol.handler = { request in
                let url = request.url!
                if url.absoluteString.hasSuffix("/v2/") {
                    return Self.response(request, 401, Data(), ["WWW-Authenticate": challenge])
                }
                if url.host == "auth.example" {
                    #expect(request.value(forHTTPHeaderField: "Authorization") == "Basic dXNlcjpwYXNz")
                    let query = URLComponents(url: url, resolvingAgainstBaseURL: false)!.queryItems!
                    #expect(query.contains(URLQueryItem(name: "scope", value: "repository:org/image:pull")))
                    #expect(query.contains(URLQueryItem(name: "service", value: "registry.example")))
                    requests.append("token")
                    return Self.response(request, 200, Data("{\"access_token\":\"token\(requests.all.count)\"}".utf8))
                }
                let auth = request.value(forHTTPHeaderField: "Authorization")
                if auth == "Bearer token1" {
                    return Self.response(request, 401, Data(), ["WWW-Authenticate": challenge])
                }
                #expect(auth == "Bearer token2")
                return Self.response(request, 200, Data("{}".utf8))
            }
            _ = try await client(OCIRegistryCredential(username: "user", password: "pass"))
                .digest("registry.example/org/image:tag")
            #expect(requests.all == ["token", "token"])
        }

        @Test func identityTokenExchange() async throws {
            MockURLProtocol.handler = { request in
                if request.url!.absoluteString.hasSuffix("/v2/") {
                    return Self.response(request, 401, Data(), ["WWW-Authenticate":
                        #"Bearer realm="https://auth.example/token",service="registry.example""#])
                }
                if request.url!.host == "auth.example" {
                    #expect(request.httpMethod == "POST")
                    // URLProtocol may represent the body as a stream on Darwin.
                    #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/x-www-form-urlencoded")
                    return Self.response(request, 200, Data(#"{"token":"exchanged"}"#.utf8))
                }
                #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer exchanged")
                return Self.response(request, 200, Data("{}".utf8))
            }
            _ = try await client(OCIRegistryCredential(identityToken: "refresh-token")).digest("registry.example/image")
        }

        @Test(arguments: [200, 404, 500])
        func limitsTokenBodiesInBothAuthenticationFlows(_ status: Int) async throws {
            MockURLProtocol.handler = { request in
                if request.url!.absoluteString.hasSuffix("/v2/") {
                    return Self.response(request, 401, Data(), ["WWW-Authenticate":
                        #"Bearer realm="https://auth.example/token",service="registry.example""#])
                }
                #expect(request.url!.host == "auth.example")
                return Self.response(request, status, Data(repeating: 0x20, count: 65537))
            }
            for credential in [OCIRegistryCredential(), OCIRegistryCredential(identityToken: "refresh")] {
                do {
                    _ = try await client(credential).digest("registry.example/image")
                    Issue.record("expected bounded token download to fail")
                } catch let error as AttestationError {
                    #expect(error.message == "failed to fetch remote image: token response exceeds 65536 bytes")
                }
            }
        }

        @Test(arguments: ["UNAUTHORIZED", "DENIED"])
        func registryAuthErrors(_ code: String) async throws {
            MockURLProtocol.handler = { request in
                if request.url!.absoluteString.hasSuffix("/v2/") { return Self.response(request) }
                return Self.response(request, 403, Data("{\"errors\":[{\"code\":\"\(code)\"}]}".utf8))
            }
            do {
                _ = try await client().digest("registry.example/image")
                Issue.record("expected registry authorization error")
            } catch let error as AttestationError {
                #expect(error.message == (code == "DENIED"
                    ? "the provided token was denied access to the requested resource, please check the token's "
                        + "expiration and repository access"
                    : "remote registry authorization failed, please authenticate with the registry and try again"))
            }
        }

        @Test func basicCredentials() async throws {
            MockURLProtocol.handler = { request in
                if request.url!.absoluteString.hasSuffix("/v2/") {
                    #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
                    return Self.response(request, 401, Data(), ["WWW-Authenticate": #"Basic realm="registry""#])
                }
                #expect(request.value(forHTTPHeaderField: "Authorization") == "Basic dXNlcjpwYXNz")
                return Self.response(request, 200, Data("{}".utf8))
            }
            _ = try await client(OCIRegistryCredential(username: "user", password: "pass"))
                .digest("registry.example/image")
        }

        #if os(macOS) || os(Linux) || os(Windows)
        @Test(arguments: ["gzip", "zstd"])
        func compressedBundleLayers(_ compression: String) async throws {
            let fixture = try RecordedOCIArtifact.load()
            let raw = Data(fixture.bundle.utf8)
            let layer = try await compression == "gzip" ? Zlib.compress(raw, wrap: .gzip) : Zstd.compress(raw)
            let layerHash = try OCIRegistryClient.hash(layer, algorithm: "sha256")
            let manifest = Data(("{\"schemaVersion\":2,\"layers\":[{\"digest\":\"" + layerHash
                + "\",\"size\":\(layer.count)}]}").utf8)
            let manifestHash = try OCIRegistryClient.hash(manifest, algorithm: "sha256")
            let index = Data(("{\"schemaVersion\":2,\"manifests\":[{\"artifactType\":\"unrelated\"},"
                + "{\"artifactType\":\"application/vnd.dev.sigstore.bundle.v0.3+json\",\"digest\":\""
                + manifestHash + "\",\"size\":\(manifest.count)}]}").utf8)
            MockURLProtocol.handler = { request in
                if request.url!.absoluteString.hasSuffix("/v2/") { return Self.response(request) }
                if request.url!.path.contains("/referrers/") {
                    return Self.response(request, 200, index, ["Content-Type": OCIRegistryClient.indexMediaType])
                }
                if request.url!.path.hasSuffix("/manifests/" + manifestHash) {
                    return Self.response(request, 200, manifest)
                }
                #expect(request.url!.path.hasSuffix("/blobs/" + layerHash))
                return Self.response(request, 200, layer)
            }
            let loaded = try await client().attestations(fixture.artifact)
            #expect(loaded.count == 1)
            #expect(loaded.first?.bundle?.protoJSON() == (try SigstoreBundle(json: raw).protoJSON()))
        }
        #endif
    }
}
#endif
