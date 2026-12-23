#if !os(Android)
import ArgumentParser
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import ForgeKit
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
                let query = Self.formQuery(upload.url)
                let name = query.first { $0.name == "name" }?.value
                #expect(upload.body == Data([0, 1, 255]))
                #expect(query.first { $0.name == "label" }?.value == (name == "asset.zip" ? "A & B" : ""))
            }
        }

        @Test func duplicatesFailBeforeAnyMutation() async throws {
            let server = Self.server(existing: true)
            do {
                try await Self.run(["v1", "notes.txt", "asset.zip"], server: server)
                Issue.record("Expected duplicate-asset error")
            } catch {
                #expect(error as? ReleaseUploadError == .duplicateAssets(["asset.zip"]))
                #expect(GhCommand.exitCode(for: error).rawValue == 1)
                #expect(!GhCommand.fullMessage(for: error).contains("Usage:"))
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
            do {
                try await Self.run(["v1", "missing.zip"], server: server)
                Issue.record("Expected missing-file error")
            } catch {
                #expect(error.localizedDescription == "no matches found for `missing.zip`")
                #expect(GhCommand.exitCode(for: error).rawValue == 1)
            }
            #expect(server.requests.isEmpty)
        }

        @Test(arguments: ["*.zip", "./*.zip", "nested/*.zip", "nested/../*.zip"])
        func expandsGlobsAndUsesUpstreamMIMETypes(pattern: String) async throws {
            let server = Self.server()
            try await Self.run(["v1", pattern], server: server)
            #expect(server.rest.filter { $0.method == "POST" }.count == 1)
            #expect(ReleaseUploadAsset(url: URL(fileURLWithPath: "a.TAR.GZ"), label: "").contentType
                    == "application/x-gtar")
        }

        @Test(arguments: [("a b.zip", "a.b.zip"), (".zip", "default.zip"),
                          ("é.zip", "e.zip"), ("日本語.zip", "default.zip")])
        func sanitizesDuplicateNames(input: (String, String)) {
            #expect(ReleaseUpload.sanitizeFileName(input.0) == input.1)
        }

        @Test func formEncodingPreservesPlusInNameAndLabel() async throws {
            let server = Self.server(existing: true, name: "app-1.0.0+5.apk")
            server.route("DELETE", "/repos/cli/cli/releases/assets/9") { (204, "") }
            try await Self.run(["v1", "app-1.0.0+5.apk#C++ SDK", "--clobber"], server: server)
            let upload = try #require(server.rest.last)
            #expect(server.rest.map(\.method) == ["GET", "DELETE", "POST"])
            #expect(URLComponents(string: upload.url)?.percentEncodedQuery
                    == "label=C%2B%2B+SDK&name=app-1.0.0%2B5.apk")
            let query = Self.formQuery(upload.url)
            #expect(query.first { $0.name == "name" }?.value == "app-1.0.0+5.apk")
            #expect(query.first { $0.name == "label" }?.value == "C++ SDK")
        }

        @Test(arguments: ["Projects [2026]", "star*dir", "question?dir", "back\\slash"])
        func globMetacharactersInWorkingDirectoryAreLiteral(component: String) async throws {
            // Backslash is a path separator on Windows, so use the other names there.
            #if os(Windows)
            if component.contains(where: { "\\*?".contains($0) }) { return }
            #endif
            for pattern in ["asset.zip", "*.zip"] {
                let server = Self.server()
                try await Self.run(["v1", pattern], server: server, directoryName: component)
                #expect(server.rest.filter { $0.method == "POST" }.count == 1)
            }
        }

        @Test func globbingInMappedHostWithMetacharactersStaysConfined() async throws {
            let root = TestTemporaryDirectory.root.appendingPathComponent("[mount]-" + UUID().uuidString)
                .resolvingSymlinksInPath()
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }
            try Data([1]).write(to: root.appendingPathComponent("a.zip"))
            let shell = Shell(environment: Environment(workingDirectory: "/workspace"))
            shell.sandbox = .confined(to: PathMapping(mounts: [.init(virtual: "/workspace", host: root.path)]),
                                      home: "/workspace")
            try await shell.withCurrent {
                for argument in ["a.zip", "*.zip", "/workspace/*.zip"] {
                    let assets = try await ReleaseUploadAsset.fromArguments([argument])
                    #expect(assets.map(\.url.lastPathComponent) == ["a.zip"])
                }
                await #expect(throws: (any Error).self) {
                    _ = try await ReleaseUploadAsset.fromArguments(["/outside/*.zip"])
                }
            }
        }

        @Test func malformedAndUnmatchedGlobsAreRuntimeErrors() async throws {
            for pattern in ["[", "no-match-*.zip"] {
                let server = Self.server()
                do {
                    try await Self.run(["v1", pattern], server: server)
                    Issue.record("Expected glob error")
                } catch {
                    #expect(GhCommand.exitCode(for: error).rawValue == 1)
                    #expect(!GhCommand.fullMessage(for: error).contains("Usage:"))
                    #expect(error as? ReleaseUploadError ==
                            (pattern == "[" ? .invalidPattern : .noMatches(pattern)))
                }
                #expect(server.requests.isEmpty)
            }
        }

        @Test func builtInMIMETypesAreAvailableOnEveryPlatform() {
            let types = ["svg": "image/svg+xml", "xml": "text/xml; charset=utf-8", "wasm": "application/wasm",
                         "gif": "image/gif", "webp": "image/webp", "avif": "image/avif",
                         "htm": "text/html; charset=utf-8", "mjs": "text/javascript; charset=utf-8"]
            for (ext, type) in types {
                #expect(ReleaseUploadAsset(url: URL(fileURLWithPath: "a." + ext), label: "").contentType == type)
            }
        }

        @Test func largeAssetUsesFileBodyAndExactLength() async throws {
            let file = TestTemporaryDirectory.root.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: file) }
            try Data([1, 2, 3]).write(to: file)
            let handle = try FileHandle(forWritingTo: file)
            let size: UInt64 = 2 * 1024 * 1024 * 1024
            try handle.truncate(atOffset: size)
            try handle.close()
            MockURLProtocol.handler = { request in
                #expect(request.httpBody == nil)
                #expect(request.httpBodyStream != nil)
                #expect(request.value(forHTTPHeaderField: "Content-Length") == String(size))
                #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer test-token")
                return (HTTPURLResponse(url: request.url!, statusCode: 201,
                                        httpVersion: nil, headerFields: nil)!, Data("{}".utf8))
            }
            let api = APIClient(configuration: Configuration(token: "test-token"), session: MockURLProtocol.session())
            _ = try await api.upload(path: "https://uploads.github.com/assets", fromFile: file,
                                     contentType: "application/octet-stream")
        }

        private static func formQuery(_ url: String) -> [URLQueryItem] {
            let query = URLComponents(string: url)?.percentEncodedQuery ?? ""
            return query.split(separator: "&").map { part in
                let pair = part.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                func decode(_ value: Substring) -> String {
                    String(value).replacingOccurrences(of: "+", with: " ").removingPercentEncoding ?? String(value)
                }
                return URLQueryItem(name: decode(pair[0]), value: pair.count == 2 ? decode(pair[1]) : "")
            }
        }

        private static func server(existing: Bool = false, name: String = "asset.zip") -> FakeGitHub {
            let server = FakeGitHub()
            server.route("GET", "/repos/cli/cli/releases/tags/v1") { (200, release(existing: existing, name: name)) }
            server.route("POST", "/repos/cli/cli/releases/42/assets") { (201, "{}") }
            return server
        }

        private static func release(existing: Bool = false, name: String = "asset.zip") -> String {
            let base = ReleaseEditTests.release(id: 42, tag: "v1")
            guard existing else { return base }
            let asset = """
            {"id":9,"node_id":"A9","name":"\(name)","content_type":"application/zip",
            "state":"uploaded","size":3,"download_count":0,"created_at":"2026-01-01T00:00:00Z",
            "updated_at":"2026-01-01T00:00:00Z",
            "url":"https://api.github.com/repos/cli/cli/releases/assets/9",
            "browser_download_url":"https://github.com/cli/cli/releases/download/v1/asset.zip"}
            """
            return base.replacingOccurrences(of: "\"assets\":[]", with: "\"assets\":[\(asset)]")
        }

        private static func run(_ args: [String], server: FakeGitHub, directoryName: String = "root") async throws {
            let parent = TestTemporaryDirectory.root.appendingPathComponent(UUID().uuidString)
            let root = parent.appendingPathComponent(directoryName)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: parent) }
            for name in ["asset.zip", "notes.txt", "app-1.0.0+5.apk"] {
                try Data([0, 1, 255]).write(to: root.appendingPathComponent(name))
            }
            let nested = root.appendingPathComponent("nested", isDirectory: true)
            try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
            try Data([0, 1, 255]).write(to: nested.appendingPathComponent("asset.zip"))
            var environment = Environment()
            environment.workingDirectory = root.path
            let shell = Shell(stdout: OutputSink(), stderr: OutputSink(), environment: environment)
            let command = try ReleaseUpload.parse(args)
            MockURLProtocol.handler = { request in
                if request.httpMethod == "POST", request.url?.path.hasSuffix("/assets") == true {
                    let query = Self.formQuery(request.url!.absoluteString)
                    let name = query.first { $0.name == "name" }?.value
                    let type = name == "notes.txt" ? "text/plain; charset=utf-8" :
                        (name?.hasSuffix(".apk") == true
                         ? "application/vnd.android.package-archive" : "application/zip")
                    #expect(request.value(forHTTPHeaderField: "Content-Type") == type)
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
