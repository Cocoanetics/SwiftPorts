#if !os(Android)
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
@testable import GhCommand

extension HTTPMockedNetworkTests {
    @Suite(.timeLimit(.minutes(1))) struct OCITokenDownloadTests {
        private func session() -> URLSession {
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [OCITokenStreamProtocol.self]
            return URLSession(configuration: config)
        }

        @Test func tokenDownloadPreservesCallerSession() async throws {
            let expected = Data(#"{"token":"bounded"}"#.utf8)
            MockURLProtocol.handler = { request in
                (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!,
                 expected)
            }
            let session = MockURLProtocol.session()
            defer { session.invalidateAndCancel() }
            let url = URL(string: "https://auth.example/token")!
            let policy = OCIRedirectPolicy(origin: url, realmRegistry: "registry.example", insecure: false)
            let (body, response) = try await OCITokenDownload.data(
                for: URLRequest(url: url), session: session, redirects: policy)
            #expect(body == expected)
            #expect(response.statusCode == 200)
            // The token helper owns and invalidates only its scoped session.
            let (subsequentBody, _) = try await session.data(for: URLRequest(url: url))
            #expect(subsequentBody == expected)
        }

        @Test(arguments: [200, 401, 404, 500])
        func cancelsOversizedStreamBeforeCompletion(_ status: Int) async throws {
            let progress = TestLockedBox(OCITokenStreamProtocol.Progress())
            let (events, continuation) = AsyncStream<Void>.makeStream()
            OCITokenStreamProtocol.nextStream.withLock {
                $0 = .init(status: status, bytes: OCITokenDownload.maximumBytes + 1, progress: progress,
                           onEnd: { continuation.yield(); continuation.finish() }, holdsOpen: true)
            }
            let session = session()
            defer { session.invalidateAndCancel() }
            let url = URL(string: "https://auth.example/token")!
            let policy = OCIRedirectPolicy(origin: url, realmRegistry: "registry.example", insecure: false)
            await #expect(throws: AttestationError("token response exceeds 65536 bytes")) {
                try await OCITokenDownload.data(for: URLRequest(url: url), session: session, redirects: policy)
            }
            // The stream stays open past the limit until stopped (#354): a download that
            // never cancels it waits here until the suite's time limit fails the test.
            for await _ in events { break }
            #expect(progress.withLock { $0.stopped })
        }

        @Test(arguments: [0, 65535, 65536])
        func acceptsBodiesUpToLimit(_ bytes: Int) async throws {
            OCITokenStreamProtocol.nextStream.withLock {
                $0 = .init(status: 500, bytes: bytes, progress: TestLockedBox(.init()), onEnd: {})
            }
            let session = session()
            defer { session.invalidateAndCancel() }
            let url = URL(string: "https://auth.example/token")!
            let policy = OCIRedirectPolicy(origin: url, realmRegistry: "registry.example", insecure: false)
            let (body, response) = try await OCITokenDownload.data(
                for: URLRequest(url: url), session: session, redirects: policy)
            #expect(body.count == bytes)
            #expect(response.statusCode == 500)
        }
    }
}
#endif
