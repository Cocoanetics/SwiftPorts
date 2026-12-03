import Foundation
import Testing
@testable import GitLab

extension GenericPackageTests {
    @Test(arguments: [Configuration.defaultUserAgent, "CustomPackageConsumer/1.2"])
    func configuredUserAgentOnUploadAndDownload(userAgent: String) async throws {
        let calls = TestLockedBox(0)
        GenericPackageURLProtocol.handler.withLock { $0 = { request in
            calls.withLock { $0 += 1 }
            #expect(request.value(forHTTPHeaderField: "User-Agent") == userAgent)
            return GenericPackageURLProtocol.response(request, status: request.httpMethod == "PUT" ? 201 : 200)
        } }
        let client = client(userAgent: userAgent)
        try await upload(client)
        _ = try await download(client)
        #expect(calls.withLock { $0 } == 2)
    }

    @Test func configuredUserAgentSurvivesRedirectsAndRetries() async throws {
        let calls = TestLockedBox(0)
        let userAgent = "CustomPackageConsumer/1.2"
        GenericPackageURLProtocol.handler.withLock { $0 = { request in
            #expect(request.value(forHTTPHeaderField: "User-Agent") == userAgent)
            let count = calls.withLock { $0 += 1; return $0 }
            switch count {
            case 1:
                return GenericPackageURLProtocol.response(request, status: 503)
            case 2:
                return GenericPackageURLProtocol.response(request, status: 302, headers: ["Location": "/relative"])
            case 3:
                return GenericPackageURLProtocol.response(request, status: 302,
                    headers: ["Location": "https://objects.example/file"])
            default:
                return GenericPackageURLProtocol.response(request)
            }
        } }
        _ = try await download(client(userAgent: userAgent))
        #expect(calls.withLock { $0 } == 4)
    }
}
