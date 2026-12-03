import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Logging
import ShellKit
import Testing
@testable import GitLab

@Suite(.serialized)
struct GenericPackageTests {
    private let sentinel = "sentinel-package-secret"
    private let binary = Data([0, 0xFF, 0x80, 10, 13, 0])
    private let url = URL(string: "https://gitlab.example/api/v4/projects/1/packages/generic/p/v/f")!

    func client(
        host: String = "gitlab.example", token: String? = nil,
        userAgent: String = Configuration.defaultUserAgent
    ) -> APIClient {
        APIClient(configuration: Configuration(host: host, token: token, userAgent: userAgent),
                  session: URLSession(configuration: GenericPackageURLProtocol.configuration()))
    }

    private func transport(
        sleep: @escaping @Sendable (TimeInterval) async throws -> Void = { _ in },
        now: Date = Date(timeIntervalSince1970: 1_000),
        configuration: URLSessionConfiguration? = nil, messages: TestLockedBox<[String]> = .init([])
    ) -> GenericPackageTransport {
        GenericPackageTransport(
            configuration: configuration ?? GenericPackageURLProtocol.configuration(),
            logger: Logger(label: "package-test") { _ in GenericPackageLogHandler(messages: messages) },
            retry: GenericPackageRetryPolicy(now: { now }, random: { 0 }, sleep: sleep))
    }

    func download(_ client: APIClient, credential: GenericPackageCredential? = nil) async throws -> Data {
        try await client.downloadGenericPackage(
            project: "1", packageName: "p", packageVersion: "v", fileName: "f", credential: credential)
    }

    func upload(_ client: APIClient, bytes: Data = Data()) async throws {
        try await client.uploadGenericPackage(
            project: "1", packageName: "p", packageVersion: "v", fileName: "f", data: bytes)
    }

    private func assertSafe(_ error: Error) {
        for text in [error.localizedDescription, String(describing: error), String(reflecting: error),
                     String(describing: (error as NSError).userInfo)] {
            #expect(!text.contains(sentinel))
        }
        guard let error = error as? APIError else { return }
        switch error {
        case .http(_, let message, let url):
            #expect(!message.contains(sentinel))
            #expect(url == GenericPackageFailure.safeURL)
        case .unauthenticated(let url), .notFound(let url):
            #expect(url == GenericPackageFailure.safeURL)
        case .transport(let underlying):
            #expect(underlying is GenericPackageFailure)
            #expect(!String(reflecting: underlying).contains(sentinel))
        case .decoding: Issue.record("Package transfers must not decode response bodies")
        }
    }

    @Test func rawComponentsAndSelfHostedPrefix() async throws {
        let seen = TestLockedBox<URLRequest?>(nil)
        let binary = binary
        GenericPackageURLProtocol.handler.withLock { handler in
            handler = { request in
                seen.withLock { $0 = request }
                return GenericPackageURLProtocol.response(request, data: binary)
            }
        }
        let result = try await client(host: "git.example:8443/gitlab/").downloadGenericPackage(
            project: "group/sub/repo", packageName: "pkg /%2F?# +\\ä", packageVersion: "1.2/3",
            fileName: "dir/file %2F?# +\\é.bin")
        #expect(result == binary)
        let request = try #require(seen.withLock { $0 })
        #expect(request.url?.absoluteString == "https://git.example:8443/gitlab/api/v4/projects/"
            + "group%2Fsub%2Frepo/packages/generic/pkg%20%2F%252F%3F%23%20%2B%5C%C3%A4/"
            + "1%2E2%2F3/dir/file%20%252F%3F%23%20%2B%5C%C3%A9%2Ebin")
        #expect(request.value(forHTTPHeaderField: "Accept-Encoding") == "identity")
    }

    @Test(arguments: ["1", "group/repo", "group%2Frepo", "../group", "a\\b", "字"])
    func projectEncoding(project: String) throws {
        let route = try GenericPackageRoute.url(
            host: "gitlab.com", project: project, packageName: "p", packageVersion: "v", fileName: "f")
        #expect(route.absoluteString.contains("/projects/" + GenericPackageRoute.escape(project) + "/packages/"))
        #expect(!route.absoluteString.contains("/../"))
    }

    @Test(arguments: ["", ".", "..", "/f", "f/", "a//b", "a/../b", "a/./b"])
    func rejectsStructuralFilename(file: String) async {
        GenericPackageURLProtocol.handler.withLock { $0 = { _ in Issue.record("Unexpected request"); return nil } }
        do {
            _ = try await client().downloadGenericPackage(
                project: "1", packageName: "p", packageVersion: "v", fileName: file)
            Issue.record("Expected rejection")
        } catch { assertSafe(error) }
    }

    @Test(arguments: ["sentinel-package-secret@gitlab.com", "gitlab.com?sentinel-package-secret",
                      "gitlab.com#sentinel-package-secret",
                      "https://gitlab.com", "", "gitlab.com/../p", "gitlab.com/%2e%2e/p", "gitlab.com/a\\b", "gitlab.com:99999"])
    func rejectsInvalidConfiguration(host: String) async {
        do { _ = try await download(client(host: host)); Issue.record("Expected rejection") }
        catch { assertSafe(error) }
    }

    @Test(arguments: [Data(), Data([0, 0xFF, 0x80, 10, 13, 0])])
    func exactUploadBytes(bytes: Data) async throws {
        let seen = TestLockedBox<URLRequest?>(nil)
        GenericPackageURLProtocol.handler.withLock { $0 = { request in
            seen.withLock { $0 = request }
            return GenericPackageURLProtocol.response(request, status: 201, data: Data("not JSON".utf8))
        } }
        try await upload(client(token: sentinel), bytes: bytes)
        let request = try #require(seen.withLock { $0 })
        #expect(request.httpMethod == "PUT")
        #expect(request.url?.path.contains("/projects/1/packages/generic/") == true)
        #expect(requestBodyData(request) == bytes)
        #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/octet-stream")
        #expect(request.value(forHTTPHeaderField: "PRIVATE-TOKEN") == sentinel)
        #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
    }

    @Test(arguments: ["private", "deploy", "job", "configured", "anonymous"])
    func credentialPrecedence(kind: String) async throws {
        let seen = TestLockedBox<URLRequest?>(nil)
        GenericPackageURLProtocol.handler.withLock { $0 = { request in
            seen.withLock { $0 = request }
            return GenericPackageURLProtocol.response(request)
        } }
        let credential: GenericPackageCredential?
        let header: String?
        switch kind {
        case "private": credential = .privateToken(sentinel); header = "PRIVATE-TOKEN"
        case "deploy": credential = .deployToken(sentinel); header = "DEPLOY-TOKEN"
        case "job": credential = .jobToken(sentinel); header = "JOB-TOKEN"
        case "configured": credential = nil; header = "PRIVATE-TOKEN"
        default: credential = nil; header = nil
        }
        let token = kind == "anonymous" ? nil : kind == "configured" ? sentinel : "overridden"
        _ = try await download(client(token: token),
                               credential: credential)
        let request = try #require(seen.withLock { $0 })
        for name in ["Authorization", "PRIVATE-TOKEN", "DEPLOY-TOKEN", "JOB-TOKEN"] {
            #expect(request.value(forHTTPHeaderField: name) == (name == header ? sentinel : nil))
        }
        if let credential {
            #expect(!String(describing: credential).contains(sentinel))
            #expect(!String(reflecting: credential).contains(sentinel))
        }
    }

    @Test(arguments: ["", "a\r\nb", "a\0b", "a\tb", "ä"])
    func rejectsInvalidHeaders(token: String) async {
        GenericPackageURLProtocol.handler.withLock { $0 = { _ in Issue.record("Unexpected request"); return nil } }
        do { _ = try await download(client(), credential: .jobToken(token)); Issue.record("Expected rejection") }
        catch { assertSafe(error) }
    }

    @Test(arguments: [200, 201, 202, 204, 206, 304, 400, 401, 403, 404, 409, 422, 429, 500, 501])
    func uploadStatusAndNoReplay(status: Int) async throws {
        let calls = TestLockedBox(0)
        GenericPackageURLProtocol.handler.withLock { $0 = { request in
            calls.withLock { $0 += 1 }
            return GenericPackageURLProtocol.response(
                request, status: status, data: Data("{\"message\":\"sentinel-package-secret\"}".utf8))
        } }
        do {
            try await upload(client(), bytes: binary)
            #expect(status == 201)
        } catch {
            #expect(status != 201)
            assertSafe(error)
            if case APIError.http(let received, _, _) = error { #expect(received == status) }
        }
        #expect(calls.withLock { $0 } == 1)
    }

    @Test(arguments: [200, 201, 204, 206, 304, 400, 401, 403, 404, 409, 501])
    func downloadStatusAndBinaryContent(status: Int) async throws {
        let binary = binary
        GenericPackageURLProtocol.handler.withLock { $0 = { request in
            GenericPackageURLProtocol.response(request, status: status,
                                               headers: ["Content-Type": "text/plain"], data: binary)
        } }
        do { #expect(try await download(client()) == binary); #expect(status == 200) }
        catch { #expect(status != 200); assertSafe(error) }
    }

    @Test(arguments: [301, 302, 303, 307, 308])
    func uploadRejectsAllRedirects(status: Int) async {
        let calls = TestLockedBox(0)
        GenericPackageURLProtocol.handler.withLock { $0 = { request in
            calls.withLock { $0 += 1 }
            return GenericPackageURLProtocol.response(request, status: status, headers: ["Location": "/destination"])
        } }
        do { try await upload(client(), bytes: binary); Issue.record("Expected rejection") }
        catch { assertSafe(error) }
        #expect(calls.withLock { $0 } == 1)
    }

    @Test func relativeAndDefaultPortRedirectsKeepCredential() async throws {
        let requests = TestLockedBox<[URLRequest]>([])
        GenericPackageURLProtocol.handler.withLock { $0 = { request in
            let count = requests.withLock { $0.append(request); return $0.count }
            if count == 1 {
                return GenericPackageURLProtocol.response(request, status: 302, headers: ["Location": "/relative"])
            }
            if count == 2 {
                return GenericPackageURLProtocol.response(request, status: 307,
                                                           headers: ["Location": "HTTPS://GITLAB.example:443/final"])
            }
            return GenericPackageURLProtocol.response(request)
        } }
        _ = try await download(client(token: sentinel))
        let seen = requests.withLock { $0 }
        #expect(seen.count == 3)
        #expect(seen[1].url?.path == "/relative")
        #expect(seen.allSatisfy { $0.value(forHTTPHeaderField: "PRIVATE-TOKEN") == sentinel })
    }

    @Test(arguments: ["https://objects.example/f?signature=object-signature", "https://gitlab.example.evil/f", "https://gitlab.example:444/f"])
    func crossOriginAndReturnChainStayAnonymous(location: String) async throws {
        let requests = TestLockedBox<[URLRequest]>([])
        GenericPackageURLProtocol.handler.withLock { $0 = { request in
            let count = requests.withLock { $0.append(request); return $0.count }
            if count <= 2 {
                return GenericPackageURLProtocol.response(request, status: 302,
                    headers: ["Location": count == 1 ? location : "https://gitlab.example/return"])
            }
            return GenericPackageURLProtocol.response(request, data: Data([0, 255]))
        } }
        #expect(try await download(client(token: sentinel)) == Data([0, 255]))
        let seen = requests.withLock { $0 }
        #expect(seen.count == 3)
        for request in seen.dropFirst() {
            for name in ["PRIVATE-TOKEN", "DEPLOY-TOKEN", "JOB-TOKEN", "Authorization", "Cookie", "Referer"] {
                #expect(request.value(forHTTPHeaderField: name) == nil)
            }
        }
    }

    @Test(arguments: ["http://gitlab.example/f", "https://sentinel-package-secret@evil.example/f", "file:///f", "",
                      "https://evil.example/f?token=sentinel-package-secret", "https://evil.example/sentinel%2Dpackage%2Dsecret", "https://[", "https://evil.example:99999/f"])
    func rejectsUnsafeRedirects(location: String) async {
        let calls = TestLockedBox(0)
        GenericPackageURLProtocol.handler.withLock { $0 = { request in
            calls.withLock { $0 += 1 }
            return GenericPackageURLProtocol.response(request, status: 302, headers: ["Location": location])
        } }
        do { _ = try await download(client(token: sentinel)); Issue.record("Expected rejection") }
        catch { assertSafe(error) }
        #expect(calls.withLock { $0 } == 1)
    }

    @Test func missingLocationAndRedirectLimit() async {
        for missing in [true, false] {
            let calls = TestLockedBox(0)
            GenericPackageURLProtocol.handler.withLock { $0 = { request in
                calls.withLock { $0 += 1 }
                return GenericPackageURLProtocol.response(request, status: 302,
                    headers: missing ? [:] : ["Location": "/loop"])
            } }
            do { _ = try await download(client()); Issue.record("Expected rejection") }
            catch { assertSafe(error) }
            #expect(calls.withLock { $0 } == (missing ? 1 : 6))
        }
    }

    @Test func sessionConfigurationRemovesImplicitCredentials() async throws {
        let config = GenericPackageURLProtocol.configuration()
        config.httpAdditionalHeaders = ["Authorization": sentinel, "Cookie": sentinel, "Referer": sentinel,
                                        "PRIVATE-TOKEN": sentinel, "DEPLOY-TOKEN": sentinel, "JOB-TOKEN": sentinel]
        config.urlCredentialStorage = .shared
        config.httpCookieStorage = .shared
        config.urlCache = .shared
        config.timeoutIntervalForRequest = 2
        config.timeoutIntervalForResource = 50
        let transport = transport(configuration: config)
        let clean = transport.sessionConfiguration
        #expect(clean.httpAdditionalHeaders?.isEmpty ?? true)
        #expect(clean.urlCredentialStorage == nil)
        #expect(clean.httpCookieStorage == nil)
        #expect(clean.urlCache == nil)
        #expect(!clean.httpShouldSetCookies)
        #expect(clean.timeoutIntervalForRequest == 2)
        #expect(clean.timeoutIntervalForResource == 30)
        GenericPackageURLProtocol.handler.withLock { $0 = { request in
            #expect(request.timeoutInterval == 2)
            for name in ["Authorization", "PRIVATE-TOKEN", "DEPLOY-TOKEN", "JOB-TOKEN", "Cookie", "Referer"] {
                #expect(request.value(forHTTPHeaderField: name) == nil)
            }
            return GenericPackageURLProtocol.response(request)
        } }
        _ = try await transport.transfer(url: url, data: nil, credential: nil, secrets: [])
    }

    @Test(arguments: [429, 500, 502, 503, 504])
    func downloadRetrySuccessAndExhaustion(status: Int) async throws {
        for succeeds in [true, false] {
            let calls = TestLockedBox(0)
            let waits = TestLockedBox<[Double]>([])
            GenericPackageURLProtocol.handler.withLock { $0 = { request in
                let count = calls.withLock { $0 += 1; return $0 }
                return GenericPackageURLProtocol.response(request, status: succeeds && count == 2 ? 200 : status)
            } }
            do {
                _ = try await transport(sleep: { delay in waits.withLock { $0.append(delay) } })
                    .transfer(url: url, data: nil, credential: nil, secrets: [])
                #expect(succeeds)
            } catch { #expect(!succeeds); assertSafe(error) }
            #expect(calls.withLock { $0 } == (succeeds ? 2 : 6))
            let expected = status == 429 ? [0.1, 0.2, 0.4, 0.8, 1.6] : (1...5).map { 0.7 * Double($0) }
            #expect(waits.withLock { $0 } == (succeeds ? [expected[0]] : expected))
        }
    }

    @Test(arguments: [URLError.timedOut, .networkConnectionLost, .dnsLookupFailed, .cannotFindHost,
                      .cannotConnectToHost,
                      .notConnectedToInternet, .badURL, .serverCertificateUntrusted, .cancelled])
    func transportFailureRetryAndUploadAmbiguity(code: URLError.Code) async {
        for upload in [true, false] {
            let calls = TestLockedBox(0)
            GenericPackageURLProtocol.handler.withLock { $0 = { _ in
                calls.withLock { $0 += 1 }
                throw NSError(domain: NSURLErrorDomain, code: code.rawValue,
                              userInfo: [NSLocalizedDescriptionKey: "sentinel-package-secret",
                                         NSURLErrorFailingURLStringErrorKey: "https://sentinel-package-secret@host/?secret"])
            } }
            do {
                _ = try await transport().transfer(url: url, data: upload ? binary : nil, credential: nil, secrets: [])
                Issue.record("Expected failure")
            } catch {
                assertSafe(error)
                if upload && code != .cancelled {
                    #expect(error.localizedDescription.contains("outcome may be unknown"))
                }
            }
            let transient = GenericPackageRetryPolicy.transient(URLError(code))
            #expect(calls.withLock { $0 } == (!upload && transient ? 6 : 1))
        }
    }

    @Test func rateLimitDelaysAndOverflow() throws {
        let now = Date(timeIntervalSince1970: 1_000)
        let policy = GenericPackageRetryPolicy(now: { now }, random: { 0 }, sleep: { _ in })
        for (headers, expected) in [
            (["Retry-After": "2"], 2.0 as Double?),
            (["RateLimit-Reset": "1003"], 3.0),
            (["Retry-After": "Thu, 01 Jan 1970 00:16:45 GMT"], 5.0),
            (["Retry-After": "31"], nil),
            (["RateLimit-Reset": "1031"], nil),
            (["RateLimit-Reset": String(repeating: "9", count: 500)], nil),
            (["Retry-After": String(repeating: "9", count: 500)], nil),
            (["Retry-After": "1e309"], nil),
            (["Retry-After": "garbage"], 0.1),
            (["Retry-After": "-1"], 0.1),
            (["Retry-After": "nan"], 0.1),
            (["Retry-After": "2", "RateLimit-Reset": "1005"], 5.0)
        ] {
            let response = HTTPURLResponse(url: url, statusCode: 429, httpVersion: nil, headerFields: headers)!
            #expect(policy.delay(attempt: 0, response: response) == expected)
        }
        let jittered = GenericPackageRetryPolicy(now: { now }, random: { 1 }, sleep: { _ in })
        #expect(abs((jittered.delay(attempt: 4, response: nil) ?? 0) - 4.5) < 0.00001)
        let tooLong = HTTPURLResponse(url: url, statusCode: 429, httpVersion: nil,
                                      headerFields: ["Retry-After": "30"])!
        #expect(jittered.delay(attempt: 0, response: tooLong) == nil)
    }

    @Test func rateLimitWaitAndNoEarlyRetry() async {
        for oversized in [true, false] {
            let calls = TestLockedBox(0)
            let waits = TestLockedBox<[Double]>([])
            GenericPackageURLProtocol.handler.withLock { $0 = { request in
                let count = calls.withLock { $0 += 1; return $0 }
                return GenericPackageURLProtocol.response(request, status: count == 1 ? 429 : 200,
                                                          headers: ["Retry-After": oversized ? "31" : "2"])
            } }
            do {
                _ = try await transport(sleep: { delay in waits.withLock { $0.append(delay) } })
                    .transfer(url: url, data: nil, credential: nil, secrets: [])
                #expect(!oversized)
            } catch { #expect(oversized); assertSafe(error) }
            #expect(calls.withLock { $0 } == (oversized ? 1 : 2))
            #expect(waits.withLock { $0 } == (oversized ? [] : [2]))
        }
    }

    @Test func cancellationDuringBackoff() async throws {
        let signal = AsyncStream<Void>.makeStream()
        let calls = TestLockedBox(0)
        GenericPackageURLProtocol.handler.withLock { $0 = { request in
            calls.withLock { $0 += 1 }
            return GenericPackageURLProtocol.response(request, status: 503)
        } }
        let transport = transport(sleep: { _ in
            signal.continuation.yield(())
            try await Task.sleep(for: .seconds(60))
        })
        let url = url
        let task = Task { try await transport.transfer(url: url, data: nil, credential: nil, secrets: []) }
        var iterator = signal.stream.makeAsyncIterator()
        _ = await iterator.next()
        task.cancel()
        do { _ = try await task.value; Issue.record("Expected cancellation") }
        catch { #expect(error is CancellationError) }
        #expect(calls.withLock { $0 } == 1)
    }

    @Test func cancellationCancelsActiveRequest() async throws {
        let started = AsyncStream<Void>.makeStream()
        let stopped = AsyncStream<Void>.makeStream()
        let calls = TestLockedBox(0)
        GenericPackageURLProtocol.stopped.withLock { $0 = { stopped.continuation.yield(()) } }
        defer { GenericPackageURLProtocol.stopped.withLock { $0 = nil } }
        GenericPackageURLProtocol.handler.withLock { $0 = { _ in
            calls.withLock { $0 += 1 }
            started.continuation.yield(())
            return nil
        } }
        let client = client()
        let task = Task { try await download(client) }
        var iterator = started.stream.makeAsyncIterator()
        _ = await iterator.next()
        task.cancel()
        do { _ = try await task.value; Issue.record("Expected cancellation") }
        catch { #expect(error is CancellationError) }
        var stoppedIterator = stopped.stream.makeAsyncIterator()
        _ = await stoppedIterator.next()
        #expect(calls.withLock { $0 } == 1)
    }

    @Test func sandboxAuthorizesEachRequestAndSanitizesDenials() async throws {
        for denyAt in [1, 2, 3] {
            let authorized = TestLockedBox<[URL]>([])
            let requests = TestLockedBox(0)
            let shell = Shell()
            let root = URL(fileURLWithPath: "/")
            shell.sandbox = Sandbox(
                documentsDirectory: root, downloadsDirectory: root, libraryDirectory: root,
                moviesDirectory: root, musicDirectory: root, picturesDirectory: root,
                sharedPublicDirectory: root, temporaryDirectory: root, trashDirectory: root,
                userDirectory: root, cachesDirectory: root, homeDirectory: root,
                authorize: { url in
                    let count = authorized.withLock { $0.append(url); return $0.count }
                    if count == denyAt { throw Sandbox.Denial(url: url, reason: "sentinel-package-secret") }
                })
            GenericPackageURLProtocol.handler.withLock { $0 = { request in
                let count = requests.withLock { $0 += 1; return $0 }
                return GenericPackageURLProtocol.response(request, status: count == 1 ? 302 : 503,
                                                          headers: ["Location": "https://objects.example/object"])
            } }
            do {
                let transport = transport()
                let url = url
                _ = try await shell.withCurrent {
                    try await transport.transfer(url: url, data: nil, credential: nil, secrets: [])
                }
                Issue.record("Expected denial")
            } catch { assertSafe(error) }
            #expect(authorized.withLock { $0.count } == denyAt)
            #expect(requests.withLock { $0 } == denyAt - 1)
        }
    }

    @Test func logsAndErrorsRedactAllExternalValues() async throws {
        let messages = TestLockedBox<[String]>([])
        GenericPackageURLProtocol.handler.withLock { $0 = { request in
            GenericPackageURLProtocol.response(request, status: 409,
                headers: ["Location": "https://sentinel-package-secret@host/?sentinel-package-secret"],
                data: Data("sentinel-package-secret".utf8))
        } }
        do {
            _ = try await transport(messages: messages).transfer(
                url: url.appendingPathComponent(sentinel), data: binary,
                credential: .deployToken(sentinel), secrets: [sentinel])
            Issue.record("Expected conflict")
        } catch { assertSafe(error) }
        let logs = messages.withLock { $0 }
        #expect(logs.count == 2)
        #expect(logs.allSatisfy { !$0.contains(sentinel) && !$0.contains("https://") })
    }
}
