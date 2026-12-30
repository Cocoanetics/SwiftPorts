#if !os(Android)  // command tests depend on ArgumentParser
import ArgumentParser
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import ShellKit
import Testing
@testable import GitHub
@testable import GhCommand

/// Repository Actions variables: the library calls and `gh variable`.
extension HTTPMockedNetworkTests {
    @Suite struct ActionsVariableTests {
        private static let repo = RepositoryReference(owner: "cli", name: "cli")
        private static let collection = "/repos/cli/cli/actions/variables"

        // MARK: Library

        @Test func getDecodesValueAndBothDates() async throws {
            let server = FakeGitHub()
            server.route("GET", "\(Self.collection)/LOCK") { (200, Self.variable("LOCK", value: "run-1")) }
            let variable = try await Self.client(server).actionsVariable(repo: Self.repo, name: "LOCK")
            #expect(variable.name == "LOCK")
            #expect(variable.value == "run-1")
            #expect(variable.createdAt == Date(timeIntervalSince1970: 1_767_225_600))
            #expect(variable.updatedAt == Date(timeIntervalSince1970: 1_767_312_000))
        }

        @Test func getThrowsNotFoundOn404() async throws {
            let server = FakeGitHub()
            server.route("GET", "\(Self.collection)/NOPE") { (404, #"{"message":"Not Found"}"#) }
            let client = Self.client(server)
            let error = await #expect(throws: APIError.self) {
                _ = try await client.actionsVariable(repo: Self.repo, name: "NOPE")
            }
            guard case .notFound = error else {
                Issue.record("expected .notFound, got \(String(describing: error))")
                return
            }
        }

        @Test func listFollowsNextLinkToTheLastPage() async throws {
            let urls = Self.servePages()
            let client = APIClient(configuration: Configuration(), session: MockURLProtocol.session())
            let variables = try await client.actionsVariables(repo: Self.repo)
            #expect(variables.map(\.name) == ["V1", "V2", "V3"])
            #expect(urls.withLock { $0 } == [
                "https://api.github.com\(Self.collection)?per_page=100",
                "https://api.github.com\(Self.collection)?per_page=100&page=2",
                "https://api.github.com\(Self.collection)?per_page=100&page=3"
            ])
        }

        @Test func createSendsNameAndValue() async throws {
            let server = FakeGitHub()
            server.route("POST", Self.collection) { (201, "{}") }
            try await Self.client(server).createActionsVariable(repo: Self.repo, name: "LOCK", value: "run-1")
            #expect(server.requests.map(\.line) == ["POST \(Self.collection)"])
            let body = try server.payload("POST \(Self.collection)")
            #expect(body as? [String: String] == ["name": "LOCK", "value": "run-1"])
        }

        @Test func createOnExistingNameThrows409WithoutPatch() async throws {
            let server = Self.existing()
            let client = Self.client(server)
            let error = await #expect(throws: APIError.self) {
                try await client.createActionsVariable(repo: Self.repo, name: "LOCK", value: "run-2")
            }
            guard case .http(status: 409, message: "Already exists", url: _) = error else {
                Issue.record("expected the 409, got \(String(describing: error))")
                return
            }
            #expect(server.requests.map(\.line) == ["POST \(Self.collection)"])
        }

        @Test func deleteAcceptsEmpty204() async throws {
            let server = FakeGitHub()
            server.route("DELETE", "\(Self.collection)/LOCK") { (204, "") }
            try await Self.client(server).deleteActionsVariable(repo: Self.repo, name: "LOCK")
            #expect(server.requests.map(\.line) == ["DELETE \(Self.collection)/LOCK"])
        }

        // MARK: gh variable

        @Test func setUpdatesOn409() async throws {
            let server = Self.existing()
            let command = try VariableSet.parse(["LOCK", "--body", "run-2"])
            let out = try await Self.output(server) {
                try await command.run(target: Self.repo, client: $0)
            }
            #expect(out.contains("Updated variable LOCK"))
            #expect(!out.contains("Created"))
            #expect(server.requests.map(\.line) == [
                "POST \(Self.collection)", "PATCH \(Self.collection)/LOCK"
            ])
            let body = try server.payload("PATCH \(Self.collection)/LOCK")
            #expect(body as? [String: String] == ["value": "run-2"])
        }

        @Test func setRethrowsOtherErrorsWithoutPatch() async throws {
            let server = FakeGitHub()
            server.route("POST", Self.collection) { (422, #"{"message":"Validation Failed"}"#) }
            let command = try VariableSet.parse(["LOCK", "--body", "run-2"])
            let error = await #expect(throws: APIError.self) {
                _ = try await Self.output(server) {
                    try await command.run(target: Self.repo, client: $0)
                }
            }
            guard case .http(status: 422, message: _, url: _) = error else {
                Issue.record("expected the 422, got \(String(describing: error))")
                return
            }
            #expect(server.requests.map(\.line) == ["POST \(Self.collection)"])
        }

        @Test func listPrintsEveryPage() async throws {
            _ = Self.servePages()
            let command = try VariableList.parse([])
            let out = try await Self.output {
                try await command.run(target: Self.repo, client: $0)
            }
            #expect(out == "V1\tv\nV2\tv\nV3\tv\n")
        }

        @Test(arguments: ["codespaces", "dependabot"])
        func otherScopesKeepTheirPaths(scope: String) async throws {
            let path = "/repos/cli/cli/\(scope)/variables"
            let server = FakeGitHub()
            server.route("GET", path) {
                (200, #"{"total_count":1,"variables":[\#(Self.variable("A", value: "1"))]}"#)
            }
            server.route("GET", "\(path)/A") { (200, Self.variable("A", value: "1")) }
            server.route("POST", path) { (409, #"{"message":"Already exists"}"#) }
            server.route("PATCH", "\(path)/A") { (204, "") }
            server.route("DELETE", "\(path)/A") { (204, "") }

            let list = try VariableList.parse(["--scope", scope])
            let get = try VariableGet.parse(["A", "--scope", scope])
            let set = try VariableSet.parse(["A", "--body", "2", "--scope", scope])
            let delete = try VariableDelete.parse(["A", "--scope", scope])
            let out = try await Self.output(server) { client in
                try await list.run(target: Self.repo, client: client)
                try await get.run(target: Self.repo, client: client)
                try await set.run(target: Self.repo, client: client)
                try await delete.run(target: Self.repo, client: client)
            }
            #expect(out.hasPrefix("A\t1\n1\n"))
            #expect(server.requests.map(\.line) == [
                "GET \(path)", "GET \(path)/A", "POST \(path)", "PATCH \(path)/A", "DELETE \(path)/A"
            ])
        }

        // MARK: Helpers

        private static func client(_ server: FakeGitHub) -> APIClient {
            MockURLProtocol.handler = server.handle
            return APIClient(configuration: Configuration(), session: MockURLProtocol.session())
        }

        /// A repository where `LOCK` already exists.
        private static func existing() -> FakeGitHub {
            let server = FakeGitHub()
            server.route("POST", collection) { (409, #"{"message":"Already exists"}"#) }
            server.route("PATCH", "\(collection)/LOCK") { (204, "") }
            return server
        }

        /// Serves three linked pages of one variable each; returns the URLs requested.
        private static func servePages() -> TestLockedBox<[String]> {
            let urls = TestLockedBox<[String]>([])
            MockURLProtocol.handler = { request in
                let url = try #require(request.url)
                let page = urls.withLock { seen -> Int in
                    seen.append(url.absoluteString)
                    return seen.count
                }
                var headers = ["Content-Type": "application/json"]
                if page < 3 {
                    let next = "https://api.github.com\(collection)?per_page=100&page=\(page + 1)"
                    headers["Link"] = "<\(next)>; rel=\"next\""
                }
                let response = try #require(HTTPURLResponse(
                    url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: headers))
                let body = #"{"total_count":3,"variables":[\#(variable("V\(page)", value: "v"))]}"#
                return (response, Data(body.utf8))
            }
            return urls
        }

        private static func output(
            _ server: FakeGitHub,
            _ body: @Sendable (APIClient) async throws -> Void
        ) async throws -> String {
            MockURLProtocol.handler = server.handle
            return try await output(body)
        }

        /// What `body` prints, run with a client on the current mock handler.
        private static func output(
            _ body: @Sendable (APIClient) async throws -> Void
        ) async throws -> String {
            let out = OutputSink()
            let shell = Shell(
                stdin: .string(""), stdout: out, stderr: OutputSink(), environment: Environment())
            let client = APIClient(configuration: Configuration(), session: MockURLProtocol.session())
            try await shell.withCurrent { try await body(client) }
            out.finish()
            return await out.readAllString()
        }

        private static func variable(_ name: String, value: String) -> String {
            """
            {"name":"\(name)","value":"\(value)",
             "created_at":"2026-01-01T00:00:00Z","updated_at":"2026-01-02T00:00:00Z"}
            """
        }
    }
}
#endif
