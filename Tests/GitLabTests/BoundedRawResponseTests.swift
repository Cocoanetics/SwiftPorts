import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import HTTPTypes
import Testing
@testable import GitLab

/// `raw(..., maxResponseBytes:)` never holds a body past its limit (#338).
@Suite(.serialized)
struct BoundedRawResponseTests {
    private static let chunk = Data(repeating: 0x61, count: 64 * 1_024)

    private func client(_ handler: @escaping StreamingURLProtocol.Handler) -> APIClient {
        StreamingURLProtocol.reset(handler)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StreamingURLProtocol.self]
        return APIClient(
            configuration: Configuration(host: "gitlab.example.com", token: "gl-secret"),
            session: URLSession(configuration: configuration))
    }

    @Test func bodyUnderTheLimitIsReturnedIntact() async throws {
        let api = client { _ in (200, ["Content-Type": "text/plain"], Array(repeating: Self.chunk, count: 3)) }
        let response = try await api.raw(method: .get, path: "projects/1/jobs/2/artifacts/a.log",
                                         maxResponseBytes: 256 * 1_024)
        #expect(response.status == 200)
        #expect(response.body == Data(repeating: 0x61, count: 3 * 64 * 1_024))
    }

    @Test func announcedLengthOverTheLimitFailsBeforeReading() async throws {
        let length = 64 * 64 * 1_024
        let api = client { _ in (200, ["Content-Length": "\(length)"], Array(repeating: Self.chunk, count: 64)) }
        await #expect {
            _ = try await api.raw(method: .get, path: "projects/1/jobs/2/artifacts/big.log",
                                  maxResponseBytes: 256 * 1_024)
        } throws: { error in
            guard case APIError.responseTooLarge(let limit, let expected, _) = error else { return false }
            return limit == 256 * 1_024 && expected == length
        }
        #expect(StreamingURLProtocol.delivered < 64)
    }

    @Test func headResponseIsNotRefusedForTheGetBodyItAnnounces() async throws {
        let api = client { _ in (200, ["Content-Length": "\(64 * 64 * 1_024)", "ETag": "abc"], []) }
        let response = try await api.raw(method: .head, path: "projects/1/jobs/2/artifacts/big.log",
                                         maxResponseBytes: 1_024)
        #expect(response.status == 200)
        #expect(response.body.isEmpty)
        #expect(response.headerFields[.eTag] == "abc")
    }

    @Test func streamedBodyPastTheLimitIsCancelled() async throws {
        let api = client { _ in (200, [:], Array(repeating: Self.chunk, count: 64)) }
        await #expect {
            _ = try await api.raw(method: .get, path: "projects/1/jobs/2/artifacts/big.log",
                                  maxResponseBytes: 256 * 1_024)
        } throws: { error in
            guard case APIError.responseTooLarge(_, let expected, _) = error else { return false }
            return expected == nil
        }
        // Stopped soon after the fifth chunk instead of receiving all 64.
        #expect(StreamingURLProtocol.delivered < 64)
    }

    @Test func withoutALimitTheWholeBodyIsBufferedAsBefore() async throws {
        let api = client { _ in (200, [:], Array(repeating: Self.chunk, count: 64)) }
        let response = try await api.raw(method: .get, path: "projects/1/jobs/2/artifacts/big.log")
        #expect(response.body.count == 64 * 64 * 1_024)
    }

    @Test func errorStatusesMapAsUsualWithTheirBodyCut() async throws {
        let missing = client { _ in (404, [:], [Data(#"{"message":"404 Not found"}"#.utf8)]) }
        await #expect {
            _ = try await missing.raw(method: .get, path: "projects/1/jobs/2/artifacts/none.log",
                                      maxResponseBytes: 1_024)
        } throws: { error in
            guard case APIError.notFound = error else { return false }
            return true
        }

        let failing = client { _ in (500, [:], Array(repeating: Self.chunk, count: 64)) }
        await #expect {
            _ = try await failing.raw(method: .get, path: "projects/1/jobs/2/artifacts/a.log",
                                      maxResponseBytes: 1_024)
        } throws: { error in
            guard case APIError.http(let status, _, _) = error else { return false }
            return status == 500
        }
    }

    @Test func redirectsKeepTheTokenOnlyOnTheSameOrigin() async throws {
        let api = client { request in
            switch request.url?.host {
            case "gitlab.example.com" where request.url?.path.hasSuffix("/a.log") == true:
                return (302, ["Location": "/api/v4/projects/1/jobs/2/artifacts/b.log"], [])
            case "gitlab.example.com":
                return (302, ["Location": "https://storage.example.net/b.log"], [])
            default:
                return (200, [:], [Data("text".utf8)])
            }
        }
        let response = try await api.raw(method: .get, path: "projects/1/jobs/2/artifacts/a.log",
                                         maxResponseBytes: 1_024)
        #expect(String(decoding: response.body, as: UTF8.self) == "text")
        let seen = StreamingURLProtocol.authorizations
        #expect(seen.map(\.host) == ["gitlab.example.com", "gitlab.example.com", "storage.example.net"])
        #expect(seen.map(\.authorization) == ["Bearer gl-secret", "Bearer gl-secret", nil])
    }
}

/// Sends its body chunk by chunk from another queue, and stops once the task
/// is cancelled, so a test can tell how much a cancelled transfer received.
/// A 3xx arrives as a plain response, as a session that follows no redirect
/// itself receives it.
final class StreamingURLProtocol: URLProtocol {
    typealias Handler = @Sendable (URLRequest) -> (Int, [String: String], [Data])

    private struct State {
        var handler: Handler?
        var delivered = 0
        var authorizations: [(host: String?, authorization: String?)] = []
    }

    private static let state = TestLockedBox(State())
    private let stopped = TestLockedBox(false)

    static func reset(_ handler: @escaping Handler) {
        state.withLock { $0 = State(handler: handler) }
    }

    static var delivered: Int { state.withLock { $0.delivered } }
    static var authorizations: [(host: String?, authorization: String?)] {
        state.withLock { $0.authorizations }
    }

    override static func canInit(with request: URLRequest) -> Bool { true }
    override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let request = request
        let handler = Self.state.withLock { state in
            state.authorizations.append(
                (request.url?.host, request.value(forHTTPHeaderField: "Authorization")))
            return state.handler
        }
        guard let handler, let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        let (status, headers, chunks) = handler(request)
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1",
                                       headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        let delivery = Delivery(loader: self)
        DispatchQueue.global().async {
            let loader = delivery.loader
            for chunk in chunks {
                if loader.stopped.withLock({ $0 }) { return }
                loader.client?.urlProtocol(loader, didLoad: chunk)
                Self.state.withLock { $0.delivered += 1 }
                Thread.sleep(forTimeInterval: 0.002)
            }
            if !loader.stopped.withLock({ $0 }) { loader.client?.urlProtocolDidFinishLoading(loader) }
        }
    }

    /// `URLProtocol` is not `Sendable` (on swift-corelibs-foundation it is
    /// explicitly unavailable), but delivering a body in chunks needs one
    /// queue besides the loading thread. Only that queue calls the client
    /// after `didReceive`, and `stopped` and the shared state are locked.
    private struct Delivery: @unchecked Sendable {
        let loader: StreamingURLProtocol
    }

    override func stopLoading() {
        stopped.withLock { $0 = true }
    }
}
