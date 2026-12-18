#if !os(Android)
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
@testable import GhCommand

@Suite struct OCIRedirectPolicyTests {
    @Test(arguments: [
        "127.1", "127.0.1", "2130706433", "0x7f000001", "0177.0.0.1", "0x7f.1", "0x7f_00_00_01",
        "10.1", "0xac100001", "0300.0250.0.1", "169.254.1.1", "0", "224.0.0.1",
        "::", "::1", "0:0:0:0:0:0:0:1", "::ffff:7f00:1", "::ffff:127.0.0.1", "0:0:0:0:0:ffff:a00:1",
        "fc00::1", "fd00::1", "fe80::1", "fe80::1%en0", "ff02::1", "ff12::1"
    ])
    func rejectsPrivateLiteralsInRealmsAndRedirects(_ host: String) async throws {
        #expect(OCIRedirectPolicy.isPrivateAddress(host))
        let authority = host.contains(":") ? "[\(host)]" : host
        let url = try #require(URL(string: "https://\(authority)/token"))
        #expect(throws: AttestationError.self) {
            try OCIRedirectPolicy.validateRealm(url, registry: "registry.example", insecure: false)
        }
        let origin = URL(string: "https://registry.example/v2/")!
        let session = URLSession(configuration: .ephemeral)
        let task = session.dataTask(with: origin)
        defer { task.cancel(); session.invalidateAndCancel() }
        let response = HTTPURLResponse(url: origin, statusCode: 302, httpVersion: nil, headerFields: nil)!
        let policy = OCIRedirectPolicy(origin: origin, realmRegistry: nil, insecure: false)
        let redirected = await withCheckedContinuation { continuation in
            policy.urlSession(session, task: task, willPerformHTTPRedirection: response,
                              newRequest: URLRequest(url: url)) { continuation.resume(returning: $0) }
        }
        #expect(redirected == nil)
    }

    @Test(arguments: [
        "8.8.8.8", "134744072", "0x08080808", "::ffff:808:808", "2001:4860:4860::8888",
        "fe08::1", "ff01::1", "0.1.2.3", "registry.example", "127.1.example", "invalid:ip", "1.2.3.999"
    ])
    func keepsPublicAddressesAndDNSNames(_ host: String) {
        #expect(!OCIRedirectPolicy.isPrivateAddress(host))
    }

    @Test func permitsExplicitLocalRegistryRealm() throws {
        try OCIRedirectPolicy.validateRealm(URL(string: "http://127.1:5000/token")!,
                                           registry: "127.1:5000", insecure: true)
    }
}
#endif
