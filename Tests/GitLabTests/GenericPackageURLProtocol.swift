import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Separate state from the REST mock so the two serialized suites can run independently.
final class GenericPackageURLProtocol: URLProtocol, @unchecked Sendable {
    typealias Handler = @Sendable (URLRequest) throws -> (HTTPURLResponse, Data)?
    static let handler = TestLockedBox<Handler?>(nil)
    static let stopped = TestLockedBox<(@Sendable () -> Void)?>(nil)

    override static func canInit(with request: URLRequest) -> Bool { true }
    override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        do {
            guard let callback = Self.handler.withLock({ $0 }) else {
                throw URLError(.badServerResponse)
            }
            guard let (response, data) = try callback(request.withUploadBody(from: task)) else { return }
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch { client?.urlProtocol(self, didFailWithError: error) }
    }

    override func stopLoading() { Self.stopped.withLock { $0 }?() }

    static func configuration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [Self.self]
        return configuration
    }

    static func response(
        _ request: URLRequest, status: Int = 200, headers: [String: String] = [:], data: Data = Data()
    ) -> (HTTPURLResponse, Data) {
        (HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!, data)
    }
}
