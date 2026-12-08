import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
@testable import GitLab

extension GenericPackageTests {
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
            for text in [error.localizedDescription, String(describing: error), String(reflecting: error),
                         String(describing: (error as NSError).userInfo)] {
                #expect(!text.contains("sentinel-package-secret"))
            }
        }
        let seen = requests.withLock { $0 }
        #expect(seen.count == 1)
        let request = try #require(seen.first)
        #expect(request.httpMethod == "PUT")
        #expect(requestBodyData(request) == bytes)
        #expect(request.value(forHTTPHeaderField: "PRIVATE-TOKEN") == "sentinel-package-secret")
    }
}
