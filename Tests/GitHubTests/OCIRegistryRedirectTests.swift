#if !os(Android)
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import ShellKit
import SwiftPortsTestSupport
import Testing
@testable import GhCommand

@Suite(.timeLimit(.minutes(1))) struct OCIRegistryRedirectTests {
    private static let authorization = "Basic c291cmNlOnNlY3JldA=="

    private func fetch(_ kind: String, from origin: URL) async throws -> (Data, HTTPURLResponse) {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 5
        config.timeoutIntervalForResource = 10
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        if kind == "token" {
            var request = URLRequest(url: origin.appendingPathComponent("token"))
            request.setValue(Self.authorization, forHTTPHeaderField: "Authorization")
            let policy = OCIRedirectPolicy(origin: request.url!, realmRegistry: origin.host! + ":\(origin.port!)",
                                           insecure: true)
            return try await OCITokenDownload.data(for: request, session: session, redirects: policy)
        }
        let reference = try OCIReference(origin.host! + ":\(origin.port!)/image")
        let registry = OCIRegistryClient(session: session, credentials: { _ in
            OCIRegistryCredential(username: "source", password: "secret")
        })
        let path = kind == "blob" ? "image/blobs/sha256:" + String(repeating: "a", count: 64)
            : "image/manifests/latest"
        return try await registry.request(reference, path: path, statuses: [200, 302])
    }

    @Test(arguments: ["manifest", "blob", "token"], ["127.1", "[::ffff:7f00:1]"])
    func realRedirectRejectsPrivateLiterals(_ kind: String, _ host: String) async throws {
        let seen = TestLockedBox<[String]>([])
        try await OCIRegistryLoopbackServer.withServer(handler: { request in
            seen.withLock { $0.append(request.uri) }
            if request.uri == "/v2/" { return (200, [:], Data()) }
            let port = request.headers.first(name: "Host")!.split(separator: ":").last!
            return (302, ["Location": "http://\(host):\(port)/blocked"], Data("redirect".utf8))
        }, body: { server in
            let (_, response) = try await fetch(kind, from: server.localhostURL)
            #expect(response.statusCode == 302)
            #expect(!seen.withLock { $0 }.contains("/blocked"))
        })
    }

    @Test(arguments: ["manifest", "blob", "token"])
    func realRedirectHonorsCallerSandbox(_ kind: String) async throws {
        let seen = TestLockedBox<[String]>([])
        try await OCIRegistryLoopbackServer.withServer(handler: { request in
            seen.withLock { $0.append(request.uri) }
            if request.uri == "/v2/" { return (200, [:], Data()) }
            let port = request.headers.first(name: "Host")!.split(separator: ":").last!
            return (302, ["Location": "http://localhost:\(port)/denied"], Data())
        }, body: { server in
            let shell = Shell(sandbox: .rooted(at: TestTemporaryDirectory.root, allowedHosts: ["127.0.0.1"]))
            let (_, response) = try await shell.withCurrent { try await fetch(kind, from: server.url) }
            #expect(response.statusCode == 302)
            #expect(!seen.withLock { $0 }.contains("/denied"))
        })
    }

    @Test(arguments: ["manifest", "blob", "token"])
    func realSameOriginRedirectKeepsAuthorization(_ kind: String) async throws {
        let seen = TestLockedBox<[String]>([])
        try await OCIRegistryLoopbackServer.withServer(handler: { request in
            seen.withLock { $0.append(request.uri) }
            if request.uri == "/v2/" { return (200, [:], Data()) }
            #expect(request.headers.first(name: "Authorization") == Self.authorization)
            return request.uri == "/final" ? (200, [:], Data("final".utf8)) : (302, ["Location": "/final"], Data())
        }, body: { server in
            let (bytes, response) = try await fetch(kind, from: server.url)
            #expect(response.statusCode == 200)
            #expect(bytes == Data("final".utf8))
            #expect(seen.withLock { $0 }.filter { $0 == "/final" }.count == 1)
        })
    }

    @Test(arguments: ["manifest", "blob", "token"])
    func realCrossOriginRedirectStripsAuthorization(_ kind: String) async throws {
        let received = TestLockedBox(0)
        try await OCIRegistryLoopbackServer.withServer(handler: { request in
            received.withLock { $0 += 1 }
            #expect(request.headers.first(name: "Authorization") == nil)
            return (200, [:], Data("final".utf8))
        }, body: { destination in
            let target = destination.localhostURL.absoluteString + "/final"
            try await OCIRegistryLoopbackServer.withServer(handler: { request in
                if request.uri == "/v2/" { return (200, [:], Data()) }
                #expect(request.headers.first(name: "Authorization") == Self.authorization)
                return (302, ["Location": target], Data())
            }, body: { source in
                let (bytes, response) = try await fetch(kind, from: source.url)
                #expect(response.statusCode == 200)
                #expect(bytes == Data("final".utf8))
                #expect(received.withLock { $0 } == 1)
            })
        })
    }

    @Test(arguments: ["manifest", "blob", "token"])
    func realRedirectBackToOriginCannotRestoreAuthorization(_ kind: String) async throws {
        let target = TestLockedBox<URL?>(nil)
        try await OCIRegistryLoopbackServer.withServer(handler: { request in
            if request.uri == "/v2/" { return (200, [:], Data()) }
            if request.uri == "/returned" {
                #expect(request.headers.first(name: "Authorization") == nil)
                return (200, [:], Data("returned".utf8))
            }
            return (302, ["Location": target.withLock { $0!.absoluteString }], Data())
        }, body: { source in
            let returned = source.url.absoluteString + "/returned"
            try await OCIRegistryLoopbackServer.withServer(handler: { request in
                #expect(request.headers.first(name: "Authorization") == nil)
                return (302, ["Location": returned], Data())
            }, body: { destination in
                target.withLock { $0 = destination.localhostURL }
                let (body, response) = try await fetch(kind, from: source.url)
                #expect(response.statusCode == 200)
                #expect(body == Data("returned".utf8))
            })
        })
    }
}
#endif
