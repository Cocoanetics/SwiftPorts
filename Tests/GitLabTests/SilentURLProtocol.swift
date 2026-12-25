import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Never answers, so that a test can report to the session's delegate itself,
/// in the order it needs. Data that a protocol loads right before it fails
/// does not reach the delegate on Apple's platforms.
final class SilentURLProtocol: URLProtocol {
    override static func canInit(with request: URLRequest) -> Bool { true }
    override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {}
    override func stopLoading() {}
}
