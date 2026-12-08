import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
@testable import GitLab

extension GenericPackageTests {
    @Test(arguments: ["sentinel-package-secret@gitlab.com", "gitlab.com?sentinel-package-secret",
                      "gitlab.com#sentinel-package-secret", "https://gitlab.com", "", "gitlab.com/../p",
                      "gitlab.com/%2e%2e/p", "gitlab.com/a\\b", "gitlab.com:99999"])
    func rejectsInvalidConfiguration(host: String) async {
        GenericPackageURLProtocol.handler.withLock { $0 = { _ in Issue.record("Unexpected request"); return nil } }
        do { _ = try await download(client(host: host)); Issue.record("Expected rejection") }
        catch {
            assertSafe(error)
            #expect(error.localizedDescription.contains("Invalid generic-package host or path components"))
        }
    }

    @Test(arguments: [Data(), Data("sentinel-package-secret".utf8)])
    func upload413ReportsConfiguredAuthorityAndSubmittedSize(bytes: Data) async throws {
        let requests = TestLockedBox<[URLRequest]>([])
        GenericPackageURLProtocol.handler.withLock { $0 = { request in
            requests.withLock { $0.append(request) }
            return GenericPackageURLProtocol.response(request, status: 413,
                data: Data("sentinel-package-secret".utf8))
        } }
        do {
            try await client(host: "git.example:8443/sentinel-package-secret/", token: "sentinel-package-secret")
                .uploadGenericPackage(
                    project: "sentinel-package-secret", packageName: "sentinel-package-secret",
                    packageVersion: "sentinel-package-secret", fileName: "sentinel-package-secret", data: bytes)
            Issue.record("Expected upload size rejection")
        } catch {
            guard case APIError.http(let status, let message, let url) = error else {
                Issue.record("Expected HTTP 413, received \(error)")
                return
            }
            #expect(status == 413)
            #expect(url.absoluteString == "https://git.example:8443/api/v4/packages/generic")
            #expect(message.contains("\(bytes.count) bytes"))
            #expect(message.contains("request body"))
            #expect(message.contains("exceeded a size limit"))
            #expect(message.contains("reverse proxy"))
            #expect(message.contains("may"))
            assertSafe(error, expectedURL: URL(string: "https://git.example:8443/api/v4/packages/generic")!)
        }
        let seen = requests.withLock { $0 }
        #expect(seen.count == 1)
        let request = try #require(seen.first)
        #expect(request.httpMethod == "PUT")
        #expect(requestBodyData(request) == bytes)
        #expect(request.value(forHTTPHeaderField: "PRIVATE-TOKEN") == "sentinel-package-secret")
    }

    @Test(arguments: [401, 404, 409, 413, 501], [true, false])
    func downloadFailuresReportOriginalAuthority(status: Int, redirected: Bool) async throws {
        let requests = TestLockedBox<[URLRequest]>([])
        GenericPackageURLProtocol.handler.withLock { $0 = { request in
            let count = requests.withLock { $0.append(request); return $0.count }
            if redirected && count == 1 {
                return GenericPackageURLProtocol.response(request, status: 302,
                    headers: ["Location": "https://objects.example/file?signature=storage-signature"])
            }
            return GenericPackageURLProtocol.response(request, status: status,
                data: Data("sentinel-package-secret storage-signature".utf8))
        } }
        do {
            _ = try await download(client(host: "git.example:8443/sentinel-package-secret/",
                                          token: "sentinel-package-secret"))
            Issue.record("Expected download failure")
        } catch {
            assertSafe(error, expectedURL: URL(string: "https://git.example:8443/api/v4/packages/generic")!)
            switch error {
            case APIError.unauthenticated: #expect(status == 401)
            case APIError.notFound: #expect(status == 404)
            case APIError.http(let received, let message, _):
                #expect(received == status)
                #expect(message == "Generic-package request failed")
            default: Issue.record("Expected HTTP failure, received \(error)")
            }
            for text in [error.localizedDescription, String(describing: error), String(reflecting: error),
                         String(describing: (error as NSError).userInfo)] {
                #expect(!text.contains("objects.example"))
                #expect(!text.contains("storage-signature"))
            }
        }
        let seen = requests.withLock { $0 }
        #expect(seen.count == (redirected ? 2 : 1))
        if redirected {
            let last = try #require(seen.last)
            for name in ["Authorization", "PRIVATE-TOKEN", "DEPLOY-TOKEN", "JOB-TOKEN", "Cookie", "Referer"] {
                #expect(last.value(forHTTPHeaderField: name) == nil)
            }
        }
    }
}
