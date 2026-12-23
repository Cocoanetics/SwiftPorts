#if !os(Android)
import ArgumentParser
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import ShellKit
import SwiftPortsTestSupport
import Testing
@testable import GitHub
@testable import GhCommand

extension HTTPMockedNetworkTests {
    @Suite struct ReleaseUploadTests {
        @Test func parsesThroughReleaseTree() throws {
            let command = try #require(GhCommand.parseAsRoot([
                "release", "upload", "v1", "a.zip", "b.txt#Notes", "--clobber", "-R", "ghe.example/o/r"
            ]) as? ReleaseUpload)
            #expect(command.tag == "v1")
            #expect(command.files == ["a.zip", "b.txt#Notes"])
            #expect(command.clobber)
            #expect(command.repo?.host == "ghe.example")
            #expect(throws: (any Error).self) { try ReleaseUpload.parse(["v1"]) }
            #expect(throws: (any Error).self) { try ReleaseUpload.parse([]) }
        }

        @Test(arguments: [false, true])
        func uploadsRawBytesToReturnedURL(draft: Bool) async throws {
            let server = FakeGitHub()
            server.route("GET", "/repos/cli/cli/releases/tags/v1") {
                draft ? (404, "{}") : (200, Self.release())
            }
            server.route("POST", "/graphql") {
                (200, #"{"data":{"repository":{"release":{"databaseId":42,"isDraft":true}}}}"#)
            }
            server.route("GET", "/repos/cli/cli/releases/42") { (200, Self.release()) }
            server.route("POST", "/repos/cli/cli/releases/42/assets") { (201, "{}") }
            try await Self.run(["v1", "asset.zip#A & B", "notes.txt"], server: server)
            let uploads = server.requests.filter { $0.method == "POST" && $0.path.hasSuffix("/assets") }
            #expect(uploads.count == 2)
            for upload in uploads {
                #expect(upload.url.hasPrefix("https://uploads.github.com/"))
                let query = URLComponents(string: upload.url)?.queryItems ?? []
                let name = query.first { $0.name == "name" }?.value
                #expect(upload.body == Data([0, 1, 255]))
                #expect(query.first { $0.name == "label" }?.value == (name == "asset.zip" ? "A & B" : ""))
            }
        }

        @Test func duplicatesFailBeforeAnyMutation() async throws {
            let server = Self.server(existing: true)
            await #expect(throws: (any Error).self) {
                try await Self.run(["v1", "notes.txt", "asset.zip"], server: server)
            }
            #expect(server.rest.allSatisfy { $0.method == "GET" })
        }

        @Test func clobberDeletesOnlyMatchingAssetBeforeUpload() async throws {
            let server = Self.server(existing: true)
            server.route("DELETE", "/repos/cli/cli/releases/assets/9") { (204, "") }
            try await Self.run(["v1", "asset.zip", "--clobber"], server: server)
            #expect(server.rest.map(\.method) == ["GET", "DELETE", "POST"])
        }

        @Test func deleteFailurePreventsUpload() async throws {
            let server = Self.server(existing: true)
            server.route("DELETE", "/repos/cli/cli/releases/assets/9") { (403, #"{"message":"Forbidden"}"#) }
            await #expect(throws: (any Error).self) {
                try await Self.run(["v1", "asset.zip", "--clobber"], server: server)
            }
            #expect(!server.rest.contains { $0.method == "POST" })
        }

        @Test func retriesServerErrorsButPropagatesClientErrors() async throws {
            for status in [500, 422] {
                let server = Self.server()
                server.route("POST", "/repos/cli/cli/releases/42/assets") { (status, "{}") }
                await #expect(throws: (any Error).self) {
                    try await Self.run(["v1", "asset.zip"], server: server)
                }
                #expect(server.rest.filter { $0.method == "POST" }.count == (status == 500 ? 4 : 1))
            }
        }

        @Test func missingFileFailsBeforeNetwork() async throws {
            let server = Self.server()
            await #expect(throws: (any Error).self) {
                try await Self.run(["v1", "missing.zip"], server: server)
            }
            #expect(server.requests.isEmpty)
        }

        @Test func expandsGlobsAndUsesUpstreamMIMETypes() async throws {
            let server = Self.server()
            try await Self.run(["v1", "*.zip"], server: server)
            #expect(server.rest.filter { $0.method == "POST" }.count == 1)
            #expect(ReleaseUploadAsset(url: URL(fileURLWithPath: "a.TAR.GZ"), label: "").contentType
                    == "application/x-gtar")
        }

        @Test(arguments: [("a b.zip", "a.b.zip"), (".zip", "default.zip"),
                          ("é.zip", "e.zip"), ("日本語.zip", "default.zip")])
        func sanitizesDuplicateNames(input: (String, String)) {
            #expect(ReleaseUpload.sanitizeFileName(input.0) == input.1)
        }

        private static func server(existing: Bool = false) -> FakeGitHub {
            let server = FakeGitHub()
            server.route("GET", "/repos/cli/cli/releases/tags/v1") { (200, release(existing: existing)) }
            server.route("POST", "/repos/cli/cli/releases/42/assets") { (201, "{}") }
            return server
        }

        private static func release(existing: Bool = false) -> String {
            let base = ReleaseEditTests.release(id: 42, tag: "v1")
            guard existing else { return base }
            let asset = """
            {"id":9,"node_id":"A9","name":"asset.zip","content_type":"application/zip",
            "state":"uploaded","size":3,"download_count":0,"created_at":"2026-01-01T00:00:00Z",
            "updated_at":"2026-01-01T00:00:00Z",
            "url":"https://api.github.com/repos/cli/cli/releases/assets/9",
            "browser_download_url":"https://github.com/cli/cli/releases/download/v1/asset.zip"}
            """
            return base.replacingOccurrences(of: "\"assets\":[]", with: "\"assets\":[\(asset)]")
        }

        private static func run(_ args: [String], server: FakeGitHub) async throws {
            let root = TestTemporaryDirectory.root.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }
            for name in ["asset.zip", "notes.txt"] {
                try Data([0, 1, 255]).write(to: root.appendingPathComponent(name))
            }
            var environment = Environment()
            environment.workingDirectory = root.path
            let shell = Shell(stdout: OutputSink(), stderr: OutputSink(), environment: environment)
            let command = try ReleaseUpload.parse(args)
            MockURLProtocol.handler = { request in
                if request.httpMethod == "POST", request.url?.path.hasSuffix("/assets") == true {
                    let query = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems
                    let name = query?.first { $0.name == "name" }?.value
                    #expect(request.value(forHTTPHeaderField: "Content-Type") ==
                            (name == "notes.txt" ? "text/plain; charset=utf-8" : "application/zip"))
                }
                return try server.handle(request)
            }
            let session = MockURLProtocol.session()
            let config = Configuration(token: "test-token")
            try await shell.withCurrent {
                try await command.run(target: RepositoryReference(owner: "cli", name: "cli"),
                                      api: APIClient(configuration: config, session: session),
                                      gql: GraphQLClient(configuration: config, session: session))
            }
        }
    }
}
#endif
