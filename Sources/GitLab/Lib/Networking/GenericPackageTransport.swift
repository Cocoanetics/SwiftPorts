import Foundation
import Logging
import ShellKit
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Inherits the injected session's configuration, not its delegate or implicit credentials.
final class GenericPackageTransport: Sendable {
    let sessionConfiguration: URLSessionConfiguration
    private let logger: Logger
    private let retry: GenericPackageRetryPolicy
    private let userAgent: String

    init(
        configuration: URLSessionConfiguration, logger: Logger,
        userAgent: String = Configuration.defaultUserAgent, retry: GenericPackageRetryPolicy = .init()
    ) {
        let isolated = (configuration.copy() as? URLSessionConfiguration) ?? .ephemeral
        isolated.httpAdditionalHeaders = nil
        isolated.httpCookieStorage = nil
        isolated.httpShouldSetCookies = false
        isolated.urlCredentialStorage = nil
        isolated.urlCache = nil
        isolated.requestCachePolicy = .reloadIgnoringLocalCacheData
        // Idle timeout only: like glab, a transfer has no total deadline beyond the
        // caller's timeoutIntervalForResource, so large packages can take as long as they need.
        isolated.timeoutIntervalForRequest = min(30, max(0.001, isolated.timeoutIntervalForRequest))
        self.sessionConfiguration = isolated
        self.logger = logger
        self.retry = retry
        self.userAgent = userAgent
    }

    func transfer(
        url: URL, data: Data?, credential: GenericPackageCredential?, secrets: [String]
    ) async throws -> Data {
        try credential?.validate()
        // FoundationNetworking can dispatch authentication to the session delegate
        // instead of the delegate passed to data(for:delegate:). Keep both the
        // rejection state and session local to this transfer, including concurrent calls.
        let delegate = GenericPackageSessionDelegate()
        let session = URLSession(configuration: sessionConfiguration, delegate: delegate, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let upload = data != nil
        let method = upload ? "PUT" : "GET"
        var selected = credential
        var retryTarget = url
        for attempt in 0...(upload ? 0 : 5) {
            var current = retryTarget
            var redirects = 0
            var responseForRetry: HTTPURLResponse?
            var failure: APIError?
            while true {
                try Task.checkCancellation()
                do { try await Shell.authorize(current) } catch {
                    try Task.checkCancellation()
                    throw GenericPackageFailure.authorizationDenied.apiError
                }
                try Task.checkCancellation()
                // Rebuild every request: neither Foundation's proposed redirect nor server
                // response headers may introduce credentials, cookies or referrers.
                var request = URLRequest(
                    url: current, cachePolicy: .reloadIgnoringLocalCacheData,
                    timeoutInterval: session.configuration.timeoutIntervalForRequest)
                request.httpMethod = method
                request.httpShouldHandleCookies = false
                request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
                request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
                if let selected { request.setValue(selected.header.value, forHTTPHeaderField: selected.header.name) }
                if let data {
                    request.httpBody = data
                    request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
                }
                logger.debug("Generic package \(method) attempt \(attempt + 1)")
                let body: Data
                let response: URLResponse
                do {
                    (body, response) = try await session.data(for: request, delegate: delegate)
                } catch {
                    try Task.checkCancellation()
                    if let status = delegate.rejectedAuthenticationStatus {
                        throw GenericPackageFailure.http(status, url: url, uploadByteCount: data?.count)
                    }
                    let nsError = error as NSError
                    let code = nsError.domain == NSURLErrorDomain ? nsError.code : 0
                    let safe = GenericPackageFailure.network(code: code, upload: upload).apiError
                    guard !upload, GenericPackageRetryPolicy.transient(error) else { throw safe }
                    failure = safe
                    break
                }
                try Task.checkCancellation()
                guard let http = response as? HTTPURLResponse else {
                    throw GenericPackageFailure.invalidResponse.apiError
                }
                let status = http.statusCode
                logger.debug("Generic package \(method) status \(status) (\(body.count) bytes)")
                if status == (upload ? 201 : 200) { return body }
                if [301, 302, 303, 307, 308].contains(status) {
                    guard !upload, redirects < 5 else { throw GenericPackageFailure.redirectRejected.apiError }
                    let next = try GenericPackageRoute.redirect(
                        http.value(forHTTPHeaderField: "Location"), from: current, secrets: secrets)
                    if !GenericPackageRoute.sameOrigin(current, next) { selected = nil }
                    current = next
                    redirects += 1
                    continue
                }
                let safe = GenericPackageFailure.http(status, url: url, uploadByteCount: data?.count)
                guard !upload, GenericPackageRetryPolicy.transient(status: status) else { throw safe }
                responseForRetry = http
                failure = safe
                break
            }
            // Retry the failed destination, not a private origin with stripped credentials.
            retryTarget = current
            guard attempt < 5, let delay = retry.delay(attempt: attempt, response: responseForRetry) else {
                throw failure ?? GenericPackageFailure.invalidResponse.apiError
            }
            try Task.checkCancellation()
            // The sleeper is internal/injectable for tests and can only leak fixed cancellation.
            do { try await retry.sleep(delay) } catch { throw CancellationError() }
        }
        throw GenericPackageFailure.invalidResponse.apiError
    }
}
