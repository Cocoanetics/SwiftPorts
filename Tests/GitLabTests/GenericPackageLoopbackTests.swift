import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Logging
import NIOHTTP1
import Testing
@testable import GitLab

struct GenericPackageLoopbackTests {
    private func transport() -> GenericPackageTransport {
        GenericPackageTransport(configuration: .ephemeral, logger: Logger(label: "package-loopback"),
                                retry: GenericPackageRetryPolicy(sleep: { _ in }))
    }

    @Test func transferInheritsCallerResourceDeadline() {
        // A 50 MB upload routinely outlasts 30 s; only the idle timeout is capped (#334).
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 120
        let clean = GenericPackageTransport(configuration: config, logger: Logger(label: "package-loopback"))
            .sessionConfiguration
        #expect(clean.timeoutIntervalForRequest == 30)
        #expect(clean.timeoutIntervalForResource == URLSessionConfiguration.ephemeral.timeoutIntervalForResource)
        #expect(clean.timeoutIntervalForResource > 30)
    }

    @Test(arguments: [301, 302, 303, 307, 308])
    func realUploadRedirectNeverReplays(status: Int) async throws {
        let seen = TestLockedBox<[String]>([])
        let server = try await GenericPackageLoopbackServer.start { request, data in
            seen.withLock { $0.append(request.uri) }
            #expect(request.method == .PUT)
            #expect(data == Data([0, 255, 128]))
            return (status, ["Location": "/replayed"], Data())
        }
        do {
            _ = try await transport().transfer(url: server.url, data: Data([0, 255, 128]),
                                               credential: .jobToken("loopback-token"), secrets: ["loopback-token"])
            Issue.record("Expected redirect rejection")
        } catch {
            #expect(error.localizedDescription.contains("redirect rejected"))
        }
        #expect(seen.withLock { $0 } == ["/"])
        await server.stop()
    }

    @Test func realSameOriginRedirectIsManuallyFollowed() async throws {
        let seen = TestLockedBox<[String]>([])
        let server = try await GenericPackageLoopbackServer.start { request, _ in
            seen.withLock { $0.append(request.uri) }
            #expect(request.headers.first(name: "PRIVATE-TOKEN") == "loopback-token")
            return request.uri == "/" ? (302, ["Location": "/file"], Data()) : (200, [:], Data([0, 255]))
        }
        do {
            let bytes = try await transport().transfer(url: server.url, data: nil,
                credential: .privateToken("loopback-token"), secrets: ["loopback-token"])
            #expect(bytes == Data([0, 255]))
            #expect(seen.withLock { $0 } == ["/", "/file"])
        } catch {
            await server.stop()
            throw error
        }
        await server.stop()
    }

    @Test func realCrossOriginRedirectStripsCredentialsAndCookies() async throws {
        let seen = TestLockedBox(0)
        let object = try await GenericPackageLoopbackServer.start { request, _ in
            seen.withLock { $0 += 1 }
            for name in ["Authorization", "PRIVATE-TOKEN", "DEPLOY-TOKEN", "JOB-TOKEN", "Cookie", "Referer"] {
                #expect(request.headers.first(name: name) == nil)
            }
            return (200, [:], Data([128, 0]))
        }
        let destination = object.url.absoluteString
        let source = try await GenericPackageLoopbackServer.start { request, _ in
            #expect(request.headers.first(name: "DEPLOY-TOKEN") == "loopback-token")
            return (302, ["Location": destination, "Set-Cookie": "registry=secret; Path=/"], Data())
        }
        do {
            let bytes = try await transport().transfer(url: source.url, data: nil,
                credential: .deployToken("loopback-token"), secrets: ["loopback-token"])
            #expect(bytes == Data([128, 0]))
            #expect(seen.withLock { $0 } == 1)
        } catch {
            await source.stop()
            await object.stop()
            throw error
        }
        await source.stop()
        await object.stop()
    }

    @Test(arguments: [true, false])
    func realAuthenticationChallengeCannotReplayUpload(upload: Bool) async throws {
        let seen = TestLockedBox(0)
        let server = try await GenericPackageLoopbackServer.start { _, _ in
            seen.withLock { $0 += 1 }
            return (401, ["WWW-Authenticate": "Basic realm=\"packages\""], Data())
        }
        do {
            _ = try await transport().transfer(url: server.url, data: upload ? Data([1]) : nil,
                                               credential: .privateToken("loopback-token"), secrets: ["loopback-token"])
            Issue.record("Expected authentication failure")
        } catch {
            #expect(!error.localizedDescription.contains("loopback-token"))
            if case APIError.unauthenticated(let url) = error {
                #expect(url.absoluteString == server.url.absoluteString + "/api/v4/packages/generic")
            } else {
                Issue.record("Expected 401 mapping, received \(error)")
            }
        }
        #expect(seen.withLock { $0 } == 1)
        await server.stop()
    }

    @Test func realLostUploadResponseCannotReplay() async throws {
        let seen = TestLockedBox(0)
        let server = try await GenericPackageLoopbackServer.start { _, _ in
            seen.withLock { $0 += 1 }
            return (0, [:], Data())
        }
        do {
            _ = try await transport().transfer(url: server.url, data: Data([1]), credential: nil, secrets: [])
            Issue.record("Expected lost response")
        } catch { #expect(error.localizedDescription.contains("outcome may be unknown")) }
        #expect(seen.withLock { $0 } == 1)
        await server.stop()
    }
}
