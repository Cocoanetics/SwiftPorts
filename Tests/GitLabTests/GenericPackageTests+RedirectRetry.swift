import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
@testable import GitLab

extension GenericPackageTests {
    @Test(arguments: [429, 503, nil] as [Int?], [true, false])
    func crossOriginRetryStaysAtStorage(status: Int?, succeeds: Bool) async throws {
        let origin = URL(string: "https://gitlab.example/private")!
        let storage = URL(string: "https://objects.example/file?signature=storage-signature")!
        let token = "storage-retry-token"
        let bytes = Data([0, 255, 128])
        let requests = TestLockedBox<[URLRequest]>([])
        let storageCalls = TestLockedBox(0)
        let waits = TestLockedBox<[Double]>([])
        GenericPackageURLProtocol.handler.withLock { $0 = { request in
            requests.withLock { $0.append(request) }
            if request.url == origin {
                guard request.value(forHTTPHeaderField: "PRIVATE-TOKEN") == token else {
                    return GenericPackageURLProtocol.response(request, status: 401)
                }
                return GenericPackageURLProtocol.response(request, status: 302,
                    headers: ["Location": storage.absoluteString])
            }
            #expect(request.url == storage)
            for name in ["Authorization", "PRIVATE-TOKEN", "DEPLOY-TOKEN", "JOB-TOKEN", "Cookie", "Referer"] {
                #expect(request.value(forHTTPHeaderField: name) == nil)
            }
            let count = storageCalls.withLock { $0 += 1; return $0 }
            if succeeds && count == 2 { return GenericPackageURLProtocol.response(request, data: bytes) }
            guard let status else { throw URLError(.networkConnectionLost) }
            return GenericPackageURLProtocol.response(request, status: status, headers: ["Retry-After": "1"])
        } }
        do {
            let result = try await transport(sleep: { delay in waits.withLock { $0.append(delay) } })
                .transfer(url: origin, data: nil, credential: .privateToken(token), secrets: [token])
            #expect(succeeds)
            #expect(result == bytes)
        } catch {
            #expect(!succeeds)
            if let status {
                guard case APIError.http(let received, _, _) = error else {
                    Issue.record("Expected storage HTTP failure, received \(error)")
                    return
                }
                #expect(received == status)
            } else {
                #expect(error.localizedDescription.contains("code \(URLError.networkConnectionLost.rawValue)"))
            }
        }
        let seen = requests.withLock { $0 }
        #expect(seen.filter { $0.url == origin }.count == 1)
        #expect(storageCalls.withLock { $0 } == (succeeds ? 2 : 6))
        #expect(waits.withLock { $0.count } == (succeeds ? 1 : 5))
        #expect(waits.withLock { $0.first } == (status == 429 ? 1 : 0.7))
    }

    @Test func anonymousRetryReturningToGitLabDoesNotRestoreCredentials() async throws {
        let origin = URL(string: "https://gitlab.example/private")!
        let storage = URL(string: "https://objects.example/file")!
        let returned = URL(string: "https://gitlab.example/returned")!
        let requests = TestLockedBox<[URLRequest]>([])
        GenericPackageURLProtocol.handler.withLock { $0 = { request in
            let count = requests.withLock { $0.append(request); return $0.count }
            if count > 1 {
                for name in ["Authorization", "PRIVATE-TOKEN", "DEPLOY-TOKEN", "JOB-TOKEN", "Cookie", "Referer"] {
                    #expect(request.value(forHTTPHeaderField: name) == nil)
                }
            }
            switch count {
            case 1:
                return GenericPackageURLProtocol.response(request, status: 302,
                    headers: ["Location": storage.absoluteString])
            case 2:
                return GenericPackageURLProtocol.response(request, status: 302,
                    headers: ["Location": returned.absoluteString])
            case 3: return GenericPackageURLProtocol.response(request, status: 503)
            default: return GenericPackageURLProtocol.response(request, data: Data([128, 0]))
            }
        } }
        let result = try await transport().transfer(url: origin, data: nil,
            credential: .privateToken("storage-retry-token"), secrets: ["storage-retry-token"])
        #expect(result == Data([128, 0]))
        #expect(requests.withLock { $0.map(\.url) } == [origin, storage, returned, returned])
    }
}
