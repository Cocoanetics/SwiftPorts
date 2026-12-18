#if !os(Android)
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
@testable import GhCommand

extension HTTPMockedNetworkTests {
    @Suite struct OCITokenDownloadTests {
        private func session() -> URLSession {
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [OCITokenStreamProtocol.self]
            return URLSession(configuration: config)
        }

        @Test(arguments: [200, 401, 404, 500])
        func cancelsOversizedStreamBeforeCompletion(_ status: Int) async throws {
            let progress = TestLockedBox(OCITokenStreamProtocol.Progress())
            let (events, continuation) = AsyncStream<Void>.makeStream()
            OCITokenStreamProtocol.nextStream.withLock {
                $0 = .init(status: status, bytes: 128 * 1024, progress: progress,
                           onEnd: { continuation.yield(); continuation.finish() })
            }
            let session = session()
            defer { session.invalidateAndCancel() }
            let url = URL(string: "https://auth.example/token")!
            let policy = OCIRedirectPolicy(origin: url, realmRegistry: "registry.example", insecure: false)
            await #expect(throws: AttestationError("token response exceeds 65536 bytes")) {
                try await OCITokenDownload.data(for: URLRequest(url: url), session: session, redirects: policy)
            }
            for await _ in events { break }
            let result = progress.withLock { $0 }
            #expect(result.stopped)
            #expect(!result.finished)
            #expect(result.emittedBytes < 128 * 1024)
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
