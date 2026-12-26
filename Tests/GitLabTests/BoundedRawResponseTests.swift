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
    // The limit plus one chunk and HTTP framing must fit the send buffer:
    // NIO 2.106.1 closes Windows sockets when a write would block.
    private static let streamedChunk = Data(repeating: 0x61, count: 8 * 1_024)
    private static let streamedLimit = 16 * 1_024

    private func client(
        defaultHeaders: [String: String] = [:], holdingAfterFirstChunk: Bool = false,
        _ handler: @escaping StreamingURLProtocol.Handler
    ) -> APIClient {
        StreamingURLProtocol.reset(handler, holdingAfterFirstChunk: holdingAfterFirstChunk)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StreamingURLProtocol.self]
        if !defaultHeaders.isEmpty { configuration.httpAdditionalHeaders = defaultHeaders }
        return APIClient(
            configuration: Configuration(host: "gitlab.example.com", token: "gl-secret"),
            session: URLSession(configuration: configuration))
    }

    private func liveClient() -> APIClient {
        APIClient(
            configuration: Configuration(host: "gitlab.example.com", token: "gl-secret"),
            session: URLSession(configuration: .ephemeral))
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
        // corelibs Foundation ignores the response disposition, so there the
        // client cancels on the first chunk: the protocol waits for that
        // verdict instead of racing a busy delegate queue with the rest.
        let api = client(holdingAfterFirstChunk: true) { _ in
            (200, ["Content-Length": "\(length)"], Array(repeating: Self.chunk, count: 64))
        }
        await #expect {
            _ = try await api.raw(method: .get, path: "projects/1/jobs/2/artifacts/big.log",
                                  maxResponseBytes: 256 * 1_024)
        } throws: { error in
            guard case APIError.responseTooLarge(let limit, let expected, _) = error else { return false }
            return limit == 256 * 1_024 && expected == length
        }
        #expect(StreamingURLProtocol.delivered <= 1)
    }

    @Test func headResponseIsNotRefusedForTheGetBodyItAnnounces() async throws {
        let api = client { _ in (200, ["Content-Length": "\(64 * 64 * 1_024)", "ETag": "abc"], []) }
        let response = try await api.raw(method: .head, path: "projects/1/jobs/2/artifacts/big.log",
                                         maxResponseBytes: 1_024)
        #expect(response.status == 200)
        #expect(response.body.isEmpty)
        #expect(response.headerFields[.eTag] == "abc")
    }

    @Test(.timeLimit(.minutes(1)))
    func streamedBodyPastTheLimitIsCancelled() async throws {
        let chunk = Self.streamedChunk
        let chunks = Array(repeating: chunk, count: 64)
        let total = 64 * chunk.count
        let limit = Self.streamedLimit
        let flushed = TestLockedBox(0)
        let finished = StreamingWriteFinish()
        let server = try await GenericPackageLoopbackServer.startStreaming(
            chunks: chunks, pauseAfterBytes: limit + chunk.count, flushed: flushed, finished: finished)
        do {
            do {
                _ = try await liveClient().raw(
                    method: .get,
                    path: server.url.appendingPathComponent("projects/1/jobs/2/artifacts/big.log").absoluteString,
                    maxResponseBytes: limit)
                Issue.record("Expected APIError.responseTooLarge")
            } catch APIError.responseTooLarge(_, let expected, _) {
                #expect(expected == nil)
                let sent = try await finished.value()
                #expect(sent > limit)
                #expect(sent < total)
            }
        } catch {
            finished.complete(flushed.withLock { $0 })
            await server.stop()
            throw error
        }
        finished.complete(flushed.withLock { $0 })
        await server.stop()
    }

    #if os(Windows)
    // Temporary final-fixture evidence for #371; remove after the Windows job passes.
    @Test(.timeLimit(.minutes(5)))
    func finalStreamingFixturePassesFiftyConsecutiveInvocations() async throws {
        for _ in 0..<50 {
            try await streamedBodyPastTheLimitIsCancelled()
            try await streamingServerOutlastsAClientThatHasNotReadYet()
        }
        print("FINAL FIXTURE: 50 consecutive cancellation and constrained-buffer invocations passed")
    }
    #endif

    /// Force the losing order from #365: reserve a tiny initial send buffer,
    /// never read, and require the complete prefix before closing the client.
    /// Without the capacity reservation Windows closes on WSAEWOULDBLOCK.
    @Test(.timeLimit(.minutes(1)))
    func streamingServerOutlastsAClientThatHasNotReadYet() async throws {
        let chunk = Self.streamedChunk
        let pause = Self.streamedLimit + chunk.count
        let reachedPause = StreamingWriteFinish()
        let finished = StreamingWriteFinish()
        let server = try await GenericPackageLoopbackServer.startStreaming(
            chunks: Array(repeating: chunk, count: 64), pauseAfterBytes: pause, flushed: TestLockedBox(0),
            reachedPause: reachedPause, finished: finished, initialSendBufferBytes: 1_024)
        do {
            let client = try await StalledHTTPClient.connect(to: server.url, receiveBufferBytes: 1_024)
            do {
                #expect(try await reachedPause.value() == pause)
            } catch {
                await client.stop()
                throw error
            }
            await client.stop()
            #expect(try await finished.value() == pause)
        } catch {
            await server.stop()
            throw error
        }
        await server.stop()
    }

    /// Whatever error ends the transfer, more than the limit is `responseTooLarge`,
    /// and a transfer that broke at the limit stays a transport error.
    @Test(.timeLimit(.minutes(1)), arguments: [1_024, 1_025])
    func brokenTransferIsTooLargeOnlyPastTheLimit(received: Int) async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [SilentURLProtocol.self]
        let delegate = BoundedResponseDelegate(limit: 1_024)
        let session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let url = try #require(URL(string: "https://gitlab.example.com/file"))
        let response = try #require(HTTPURLResponse(
            url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil))

        let load = Task { try await delegate.load(URLRequest(url: url), in: session) }
        var started: URLSessionDataTask?
        while started == nil {
            let tasks = await withCheckedContinuation { continuation in
                session.getAllTasks { continuation.resume(returning: $0) }
            }
            started = tasks.first as? URLSessionDataTask
            await Task.yield()
        }
        let task = try #require(started)
        delegate.urlSession(session, dataTask: task, didReceive: response) { _ in }
        delegate.urlSession(session, dataTask: task, didReceive: Data(repeating: 0x61, count: received))
        delegate.urlSession(session, task: task, didCompleteWithError: URLError(.networkConnectionLost))

        switch await load.result {
        case .success(.tooLarge(announced: nil)):
            #expect(received > 1_024)
        case .failure(let error as URLError):
            #expect(received == 1_024)
            #expect(error.code == .networkConnectionLost)
        case let other:
            Issue.record("unexpected outcome \(other)")
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func streamingWriteFinishUnblocksOnCancellation() async throws {
        for wait in [false, true] {
            let finished = StreamingWriteFinish()
            let task = Task { try await finished.value() }
            if wait { try await Task.sleep(for: .milliseconds(5)) }
            task.cancel()
            await #expect(throws: CancellationError.self) {
                _ = try await task.value
            }
        }
    }

    @Test func withoutALimitTheWholeBodyIsBufferedAsBefore() async throws {
        let body = Data(repeating: 0x61, count: 64 * 64 * 1_024)
        let server = try await GenericPackageLoopbackServer.start { _, _ in (200, [:], body) }
        do {
            let response = try await liveClient().raw(
                method: .get,
                path: server.url.appendingPathComponent("projects/1/jobs/2/artifacts/big.log").absoluteString)
            #expect(response.body.count == body.count)
            #expect(response.body == body)
            await server.stop()
        } catch {
            await server.stop()
            throw error
        }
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
        let seen = StreamingURLProtocol.requests
        #expect(seen.map(\.host) == ["gitlab.example.com", "gitlab.example.com", "storage.example.net"])
        #expect(seen.map(\.authorization) == ["Bearer gl-secret", "Bearer gl-secret", nil])
    }

    @Test func sessionDefaultHeadersGoOnlyToTheSameOrigin() async throws {
        let api = client(defaultHeaders: ["PRIVATE-TOKEN": "glpat-session", "X-Trace": "abc"]) { request in
            request.url?.host == "gitlab.example.com"
                ? (302, ["Location": "https://storage.example.net/b.log"], [])
                : (200, [:], [Data("text".utf8)])
        }
        _ = try await api.raw(method: .get, path: "projects/1/jobs/2/artifacts/a.log", maxResponseBytes: 1_024)
        let seen = StreamingURLProtocol.requests
        #expect(seen.map(\.privateToken) == ["glpat-session", nil])
        #expect(seen.map(\.trace) == ["abc", nil])
        #expect(seen.map(\.authorization) == ["Bearer gl-secret", nil])
    }

    @Test func ordinaryHeaderValuesAreNotTreatedAsRedirectSecrets() async throws {
        let api = client { request in
            request.url?.path.hasSuffix("/play") == true
                ? (302, ["Location": "/api/v4/projects/1/jobs/2"], [])
                : (200, [:], [Data("{}".utf8)])
        }
        let response = try await api.raw(
            method: .post, path: "projects/1/jobs/2/play", body: Data("{}".utf8),
            extraHeaders: [.contentLength: "2", HTTPField.Name("X-Trace")!: "1"],
            maxResponseBytes: 1_024)
        #expect(response.status == 200)
        #expect(String(decoding: response.body, as: UTF8.self) == "{}")
    }

    @Test(arguments: [302, 303])
    func realPostRedirectToGetClearsBodyFramingHeaders(status: Int) async throws {
        struct Captured {
            let method: String
            let uri: String
            let body: Data
            let contentType: String?
            let contentLength: String?
            let transferEncoding: String?
            let trace: String?
        }
        let seen = TestLockedBox<[Captured]>([])
        let server = try await GenericPackageLoopbackServer.start { head, body in
            seen.withLock {
                $0.append(Captured(
                    method: head.method.rawValue,
                    uri: head.uri,
                    body: body,
                    contentType: head.headers.first(name: "Content-Type"),
                    contentLength: head.headers.first(name: "Content-Length"),
                    transferEncoding: head.headers.first(name: "Transfer-Encoding"),
                    trace: head.headers.first(name: "X-Trace")))
            }
            return head.uri.hasSuffix("/play")
                ? (status, ["Location": "/api/v4/projects/1/jobs/2"], Data())
                : (200, [:], Data("{}".utf8))
        }
        do {
            let response = try await liveClient().raw(
                method: .post,
                path: server.url.appendingPathComponent("api/v4/projects/1/jobs/2/play").absoluteString,
                body: Data("{}".utf8),
                extraHeaders: [.contentLength: "2", HTTPField.Name("X-Trace")!: "1"],
                maxResponseBytes: 1_024)
            #expect(response.status == 200)
            #expect(String(decoding: response.body, as: UTF8.self) == "{}")
            let requests = seen.withLock { $0 }
            #expect(requests.map(\.method) == ["POST", "GET"])
            #expect(requests.last?.uri == "/api/v4/projects/1/jobs/2")
            #expect(requests.last?.body.isEmpty == true)
            #expect(requests.last?.contentType == nil)
            #expect(requests.last?.contentLength == nil)
            #expect(requests.last?.transferEncoding == nil)
            #expect(requests.last?.trace == "1")
        } catch {
            await server.stop()
            throw error
        }
        await server.stop()
    }

    @Test func refusedAuthenticationChallengeStillMapsUnauthenticated() async throws {
        let server = try await GenericPackageLoopbackServer.start { _, _ in
            (401, ["WWW-Authenticate": "Basic realm=\"gitlab\""], Data())
        }
        await #expect {
            _ = try await liveClient().raw(
                method: .get, path: server.url.absoluteString, maxResponseBytes: 1_024)
        } throws: { error in
            guard case APIError.unauthenticated = error else { return false }
            return true
        }
        await server.stop()
    }

    @Test func authenticationChallengeClassificationPreservesNonHTTPAndProxyStatus() throws {
        let url = try #require(URL(string: "https://gitlab.example.com/api/v4/projects/1"))
        let http401 = try #require(HTTPURLResponse(
            url: url, statusCode: 401, httpVersion: "HTTP/1.1", headerFields: nil))
        let http407 = try #require(HTTPURLResponse(
            url: url, statusCode: 407, httpVersion: "HTTP/1.1", headerFields: nil))

        #expect(BoundedResponseDelegate.rejectedAuthentication(
            authenticationMethod: "NSURLAuthenticationMethodClientCertificate",
            protocolName: "https", isProxy: false, failureResponse: nil) == nil)
        #expect(BoundedResponseDelegate.rejectedAuthentication(
            authenticationMethod: NSURLAuthenticationMethodHTTPBasic,
            protocolName: nil, isProxy: true, failureResponse: http407) == .response(http407))
        #expect(BoundedResponseDelegate.rejectedAuthentication(
            authenticationMethod: NSURLAuthenticationMethodHTTPBasic,
            protocolName: nil, isProxy: true, failureResponse: nil) == nil)
        #expect(BoundedResponseDelegate.rejectedAuthentication(
            authenticationMethod: NSURLAuthenticationMethodHTTPBasic,
            protocolName: "https", isProxy: false, failureResponse: nil) == .status(401))
        #expect(BoundedResponseDelegate.rejectedAuthentication(
            authenticationMethod: NSURLAuthenticationMethodHTTPBasic,
            protocolName: "https", isProxy: false, failureResponse: http401) == .response(http401))
        #expect(BoundedResponseDelegate.rejectedAuthentication(
            authenticationMethod: NSURLAuthenticationMethodDefault,
            protocolName: "ftp", isProxy: false, failureResponse: nil) == nil)
    }

    #if !canImport(FoundationNetworking)
    @Test func refusedNonHTTPAndProxyChallengesDoNotSynthesize401() async throws {
        let url = try #require(URL(string: "https://gitlab.example.com/api/v4/projects/1"))
        let clientCertSpace = URLProtectionSpace(
            host: "gitlab.example.com", port: 443, protocol: NSURLProtectionSpaceHTTPS,
            realm: nil, authenticationMethod: NSURLAuthenticationMethodClientCertificate)
        let certAPI = challengeClient(
            space: clientCertSpace, failureResponse: nil, error: URLError(.clientCertificateRequired))
        await #expect {
            _ = try await certAPI.raw(method: .get, path: "projects/1", maxResponseBytes: 1_024)
        } throws: { error in
            guard case APIError.transport = error else { return false }
            return true
        }

        let proxySpace = URLProtectionSpace(
            proxyHost: "proxy.example.com", port: 8080, type: NSURLProtectionSpaceHTTPProxy,
            realm: "proxy", authenticationMethod: NSURLAuthenticationMethodHTTPBasic)
        let proxy407 = try #require(HTTPURLResponse(
            url: url, statusCode: 407, httpVersion: "HTTP/1.1",
            headerFields: ["Proxy-Authenticate": "Basic realm=\"proxy\""]))
        let proxy407API = challengeClient(
            space: proxySpace, failureResponse: proxy407, error: URLError(.cancelled))
        await #expect {
            _ = try await proxy407API.raw(method: .get, path: "projects/1", maxResponseBytes: 1_024)
        } throws: { error in
            guard case APIError.http(let status, _, _) = error else { return false }
            return status == 407
        }

        let proxyNoResponseAPI = challengeClient(
            space: proxySpace, failureResponse: nil, error: URLError(.cancelled))
        await #expect {
            _ = try await proxyNoResponseAPI.raw(method: .get, path: "projects/1", maxResponseBytes: 1_024)
        } throws: { error in
            guard case APIError.transport = error else { return false }
            return true
        }

        let originBasicSpace = URLProtectionSpace(
            host: "gitlab.example.com", port: 443, protocol: NSURLProtectionSpaceHTTPS,
            realm: "gitlab", authenticationMethod: NSURLAuthenticationMethodHTTPBasic)
        let originBasicAPI = challengeClient(
            space: originBasicSpace, failureResponse: nil, error: URLError(.cancelled))
        await #expect {
            _ = try await originBasicAPI.raw(method: .get, path: "projects/1", maxResponseBytes: 1_024)
        } throws: { error in
            guard case APIError.unauthenticated = error else { return false }
            return true
        }
    }

    private func challengeClient(
        space: URLProtectionSpace, failureResponse: HTTPURLResponse?, error: URLError
    ) -> APIClient {
        ChallengeURLProtocol.reset(space: space, failureResponse: failureResponse, error: error)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ChallengeURLProtocol.self]
        return APIClient(
            configuration: Configuration(host: "gitlab.example.com", token: "gl-secret"),
            session: URLSession(configuration: configuration))
    }
    #endif

    @Test func redirectsFollowURLSessionMethodRules() async throws {
        struct RedirectExpectation {
            let status: Int
            let method: String
            let contentType: String?
            let contentLength: String?
            let contentEncoding: String?
        }
        let cases = [
            RedirectExpectation(
                status: 303, method: "GET", contentType: nil, contentLength: nil, contentEncoding: nil),
            RedirectExpectation(
                status: 302, method: "GET", contentType: nil, contentLength: nil, contentEncoding: nil),
            RedirectExpectation(
                status: 307, method: "POST", contentType: "application/json; charset=utf-8",
                contentLength: "2", contentEncoding: "identity")
        ]
        for item in cases {
            let api = client { request in
                request.url?.path.hasSuffix("/play") == true
                    ? (item.status, ["Location": "/api/v4/projects/1/jobs/2"], [])
                    : (200, [:], [Data("{}".utf8)])
            }
            _ = try await api.raw(
                method: .post, path: "projects/1/jobs/2/play", body: Data("{}".utf8),
                extraHeaders: [.contentLength: "2", .contentEncoding: "identity", .transferEncoding: "chunked"],
                maxResponseBytes: 1_024)
            let seen = StreamingURLProtocol.requests
            #expect(seen.map(\.method) == ["POST", item.method], "status \(item.status)")
            #expect(seen.last?.contentType == item.contentType, "status \(item.status)")
            #expect(seen.last?.contentLength == item.contentLength, "status \(item.status)")
            #expect(seen.last?.contentEncoding == item.contentEncoding, "status \(item.status)")
            if item.method == "GET" {
                #expect(seen.last?.transferEncoding == nil, "status \(item.status)")
            }
        }

        var request = HTTPRequest(method: .post, url: try #require(URL(string: "https://gitlab.example.com/play")))
        request.headerFields[.contentType] = "application/json"
        request.headerFields[.contentLength] = "2"
        request.headerFields[.transferEncoding] = "chunked"
        request.headerFields[.contentEncoding] = "gzip"
        var body: Data? = Data("{}".utf8)
        BoundedResponseTransport.clearBody(on: &request, body: &body)
        #expect(body == nil)
        #expect(request.headerFields[.contentType] == nil)
        #expect(request.headerFields[.contentLength] == nil)
        #expect(request.headerFields[.transferEncoding] == nil)
        #expect(request.headerFields[.contentEncoding] == nil)
    }

    @Test(.timeLimit(.minutes(1)))
    func cancellationEndsTheRequestInsteadOfHanging() async throws {
        // Held after the first chunk until stopped (#354), so a busy runner cannot deliver
        // the whole body before the cancellation lands.
        let api = client(holdingAfterFirstChunk: true) { _ in (200, [:], Array(repeating: Self.chunk, count: 64)) }
        for delay in [0, 1, 5] {
            let task = Task {
                try await api.raw(method: .get, path: "projects/1/jobs/2/artifacts/big.log",
                                  maxResponseBytes: 64 * 64 * 1_024)
            }
            if delay > 0 { try await Task.sleep(for: .milliseconds(delay)) }
            task.cancel()
            guard case .failure = await task.result else {
                Issue.record("a cancelled request after \(delay) ms returned a response")
                continue
            }
        }
    }
}

/// Sends its body chunk by chunk from another queue, and stops once the task
/// is cancelled, so a test can tell how much a cancelled transfer received.
/// Holding after the first chunk, it waits (up to 10 s) for the task to stop
/// before sending more, the way a socket's back-pressure would, so a test of
/// an early refusal doesn't race the client's delegate queue. A 3xx arrives
/// as a plain response, as a session that follows no redirect itself
/// receives it.
final class StreamingURLProtocol: URLProtocol {
    typealias Handler = @Sendable (URLRequest) -> (Int, [String: String], [Data])

    private struct State {
        var handler: Handler?
        var holdsAfterFirstChunk = false
        var delivered = 0
        var requests: [Seen] = []
    }

    private static let state = TestLockedBox(State())
    private let stopped = TestLockedBox(false)
    private let stopSignal = DispatchSemaphore(value: 0)

    static func reset(_ handler: @escaping Handler, holdingAfterFirstChunk: Bool = false) {
        state.withLock { $0 = State(handler: handler, holdsAfterFirstChunk: holdingAfterFirstChunk) }
    }

    static var delivered: Int { state.withLock { $0.delivered } }
    struct Seen {
        let host: String?
        let method: String?
        let authorization: String?
        let privateToken: String?
        let trace: String?
        let contentType: String?
        let contentLength: String?
        let contentEncoding: String?
        let transferEncoding: String?
    }

    static var requests: [Seen] { state.withLock { $0.requests } }

    override static func canInit(with request: URLRequest) -> Bool { true }
    override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let request = request
        let (handler, holds) = Self.state.withLock { state in
            state.requests.append(Seen(
                host: request.url?.host, method: request.httpMethod,
                authorization: request.value(forHTTPHeaderField: "Authorization"),
                privateToken: request.value(forHTTPHeaderField: "PRIVATE-TOKEN"),
                trace: request.value(forHTTPHeaderField: "X-Trace"),
                contentType: request.value(forHTTPHeaderField: "Content-Type"),
                contentLength: request.value(forHTTPHeaderField: "Content-Length"),
                contentEncoding: request.value(forHTTPHeaderField: "Content-Encoding"),
                transferEncoding: request.value(forHTTPHeaderField: "Transfer-Encoding")))
            return (state.handler, state.holdsAfterFirstChunk)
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
            for (index, chunk) in chunks.enumerated() {
                if loader.stopped.withLock({ $0 }) { return }
                loader.client?.urlProtocol(loader, didLoad: chunk)
                Self.state.withLock { $0.delivered += 1 }
                if holds, index == 0 {
                    _ = loader.stopSignal.wait(timeout: .now() + 10)
                } else {
                    Thread.sleep(forTimeInterval: 0.002)
                }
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
        stopSignal.signal()
    }
}

#if !canImport(FoundationNetworking)
/// Fires one configured `URLAuthenticationChallenge` so tests can verify how
/// `BoundedResponseDelegate` handles client-certificate and proxy challenges.
final class ChallengeURLProtocol: URLProtocol {
    private struct Config: @unchecked Sendable {
        var space: URLProtectionSpace?
        var failureResponse: HTTPURLResponse?
        var error: URLError = URLError(.cancelled)
    }

    private static let config = TestLockedBox(Config())

    static func reset(space: URLProtectionSpace, failureResponse: HTTPURLResponse?, error: URLError) {
        config.withLock {
            $0 = Config(space: space, failureResponse: failureResponse, error: error)
        }
    }

    override static func canInit(with request: URLRequest) -> Bool { true }
    override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let current = Self.config.withLock { $0 }
        guard let space = current.space else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        let sender = Sender(loader: self, error: current.error)
        let challenge = URLAuthenticationChallenge(
            protectionSpace: space, proposedCredential: nil, previousFailureCount: 0,
            failureResponse: current.failureResponse, error: nil, sender: sender)
        client?.urlProtocol(self, didReceive: challenge)
    }

    override func stopLoading() {}

    private final class Sender: NSObject, URLAuthenticationChallengeSender, @unchecked Sendable {
        private let loader: ChallengeURLProtocol
        private let error: URLError

        init(loader: ChallengeURLProtocol, error: URLError) {
            self.loader = loader
            self.error = error
        }

        func use(_ credential: URLCredential, for challenge: URLAuthenticationChallenge) {
            loader.client?.urlProtocol(loader, didFailWithError: URLError(.userAuthenticationRequired))
        }

        func continueWithoutCredential(for challenge: URLAuthenticationChallenge) {
            loader.client?.urlProtocol(loader, didFailWithError: error)
        }

        func cancel(_ challenge: URLAuthenticationChallenge) {
            loader.client?.urlProtocol(loader, didFailWithError: error)
        }
    }
}
#endif
