#if !os(Android)
import Foundation
import SwiftPortsTestSupport
import Testing
@testable import GhCommand

@Suite struct OCIReferenceTests {
    @Test(arguments: [
        ("ubuntu", "index.docker.io", "library/ubuntu", "latest"),
        ("docker.io/ubuntu:24.04", "index.docker.io", "library/ubuntu", "24.04"),
        ("example/image:TAG", "index.docker.io", "example/image", "TAG"),
        ("ghcr.io/owner/image:release", "ghcr.io", "owner/image", "release"),
        ("localhost:5000/image", "localhost:5000", "image", "latest"),
        ("[::1]:5000/image", "[::1]:5000", "image", "latest")
    ])
    func references(_ name: String, _ registry: String, _ repository: String, _ identifier: String) throws {
        let reference = try OCIReference(name)
        #expect(reference.original == name)
        #expect(reference.registry == registry)
        #expect(reference.repository == repository)
        #expect(reference.identifier == identifier)
    }

    @Test func taggedDigest() throws {
        let digest = "sha256:" + String(repeating: "a", count: 64)
        let reference = try OCIReference("ghcr.io/org/image:tag@" + digest)
        #expect(reference.identifier == digest)
        #expect(reference.isDigest)
    }

    @Test(arguments: ["", "UPPER", "ghcr.io/Owner/image", "a//b", "image:", "https://ghcr.io/a", "a@sha256:abcd",
                      "image@md5:" + String(repeating: "a", count: 32)])
    func rejectsInvalidNames(_ name: String) {
        #expect(throws: AttestationError.self) { try OCIReference(name) }
    }

    @Test func uppercaseRepositoryDiagnosticMatchesUpstream() {
        #expect(throws: AttestationError(
            "artifact ghcr.io/Owner/image is not a valid registry reference: repository name must be lowercase")) {
            try OCIReference("ghcr.io/Owner/image")
        }
    }

    @Test func challenge() throws {
        let parsed = try #require(OCIRegistryChallenge(
            #"Bearer realm="https://auth.example/token?a=b,c=d",service="example",scope="repository:a/b:pull""#))
        #expect(parsed.scheme == "bearer")
        #expect(parsed.parameters["realm"] == "https://auth.example/token?a=b,c=d")
        #expect(parsed.parameters["scope"] == "repository:a/b:pull")
    }

    @Test func dockerConfigAndHelperPrecedence() async throws {
        let directory = ScopedTemporaryDirectory(name: "oci-keychain-\(UUID().uuidString)")
        let config = directory.url.appendingPathComponent("config.json")
        let data = Data((#"{"auths":{"ghcr.io":{"auth":"dXNlcjpwYXNz"}},"credsStore":"global","#
            + #""credHelpers":{"ghcr.io":"specific"}}"#).utf8)
        try data.write(to: config)
        let path = directory.url.path
        let log = AttestationRequestLog()
        let keychain = OCIRegistryKeychain(
            environment: { $0 == "DOCKER_CONFIG" ? path : nil }, home: directory.url, helper: { helper, target in
            log.append(helper + " " + target)
            return target == "ghcr.io" ? OCIRegistryCredential(username: "helper", password: "secret")
                : OCIRegistryCredential()
        })
        let credential = try await keychain.resolve(OCIReference("ghcr.io/org/image"))
        #expect(credential.username == "helper")
        #expect(log.all == ["global ghcr.io/org/image", "specific ghcr.io"])
    }

    @Test func inlineDockerAuthAndNoGitHubTokenFallback() async throws {
        let directory = ScopedTemporaryDirectory(name: "oci-auth-\(UUID().uuidString)")
        let config = directory.url.appendingPathComponent("config.json")
        try Data(#"{"auths":{"https://ghcr.io/v1/":{"auth":"dXNlcjpwYXNz"}}}"#.utf8).write(to: config)
        let path = directory.url.path
        let keychain = OCIRegistryKeychain(environment: { key in
            key == "DOCKER_CONFIG" ? path : (key == "GH_TOKEN" ? "github-api-token" : nil)
        }, home: directory.url)
        #expect(try await keychain.resolve(OCIReference("ghcr.io/org/image"))
            == OCIRegistryCredential(username: "user", password: "pass"))
        #expect(try await keychain.resolve(OCIReference("example.com/org/image")) == OCIRegistryCredential())
    }

    @Test func podmanAndDockerHubAuth() async throws {
        let directory = ScopedTemporaryDirectory(name: "oci-podman-\(UUID().uuidString)")
        let config = directory.url.appendingPathComponent("auth.json")
        try Data(#"{"auths":{"https://index.docker.io/v1/":{"identitytoken":"refresh"}}}"#.utf8).write(to: config)
        let path = config.path
        let keychain = OCIRegistryKeychain(
            environment: { $0 == "REGISTRY_AUTH_FILE" ? path : nil }, home: directory.url)
        #expect(try await keychain.resolve(OCIReference("ubuntu")) == OCIRegistryCredential(identityToken: "refresh"))
    }

    @Test func realmBoundaries() throws {
        #expect(throws: AttestationError.self) {
            try OCIRedirectPolicy.validateRealm(URL(string: "http://auth.example/token")!,
                                               registry: "ghcr.io", insecure: false)
        }
        #expect(throws: AttestationError.self) {
            try OCIRedirectPolicy.validateRealm(URL(string: "https://169.254.169.254/token")!,
                                               registry: "ghcr.io", insecure: false)
        }
        try OCIRedirectPolicy.validateRealm(URL(string: "http://127.0.0.1:5000/token")!,
                                           registry: "127.0.0.1:5000", insecure: true)
    }
}
#endif
