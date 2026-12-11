import Foundation
import HTTPTypes
import HTTPTypesFoundation
import ShellKit
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Receives one REST response without ever holding more than `limit` body
/// bytes: a successful response announced or streamed past the limit is
/// cancelled and reported as ``APIError/responseTooLarge(limit:expectedLength:url:)``;
/// an error body is cut at the limit and mapped as usual.
///
/// Inherits the injected session's configuration (protocol classes, timeouts,
/// proxies), not its delegate, cookies, stored credentials or cache; its
/// default headers move onto the first request. Redirects return here
/// instead of being followed by Foundation, so every hop is authorized again,
/// follows URLSession's method rules, and a hop to another origin carries
/// only `Accept`, `User-Agent` and `Content-Type`.
struct BoundedResponseTransport: Sendable {
    let sessionConfiguration: URLSessionConfiguration
    let defaultHeaders: [String: String]
    static let maxRedirects = 5

    init(sessionConfiguration configuration: URLSessionConfiguration) {
        let isolated = (configuration.copy() as? URLSessionConfiguration) ?? .ephemeral
        defaultHeaders = (configuration.httpAdditionalHeaders ?? [:]).reduce(into: [:]) { headers, pair in
            if let name = pair.key as? String, let value = pair.value as? String { headers[name] = value }
        }
        isolated.httpAdditionalHeaders = nil
        isolated.httpCookieStorage = nil
        isolated.httpShouldSetCookies = false
        isolated.urlCredentialStorage = nil
        isolated.urlCache = nil
        isolated.requestCachePolicy = .reloadIgnoringLocalCacheData
        sessionConfiguration = isolated
    }

    func transfer(
        _ request: HTTPRequest, body: Data?, limit: Int, token: String?
    ) async throws -> (data: Data, response: HTTPResponse, url: URL) {
        let delegate = BoundedResponseDelegate(limit: max(0, limit))
        let session = URLSession(configuration: sessionConfiguration, delegate: delegate, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        guard var current = request.url else { throw URLError(.badURL) }
        var request = request
        for (name, value) in defaultHeaders {
            guard let field = HTTPField.Name(name), request.headerFields[field] == nil else { continue }
            request.headerFields[field] = value
        }
        // Header values that could identify the caller must not leak into a Location either.
        let secrets = [token].compactMap { $0 } + request.headerFields
            .filter { ![.accept, .userAgent, .contentType].contains($0.name) }.map(\.value)
        var body = body
        var redirects = 0
        while true {
            try Task.checkCancellation()
            guard var urlRequest = URLRequest(httpRequest: request) else { throw URLError(.badURL) }
            urlRequest.httpBody = body
            urlRequest.httpShouldHandleCookies = false
            let outcome = try await delegate.load(urlRequest, in: session)
            switch outcome {
            case .tooLarge(let announced):
                throw APIError.responseTooLarge(limit: limit, expectedLength: announced, url: current)
            case .complete(let http, let data):
                let status = http.statusCode
                guard [301, 302, 303, 307, 308].contains(status) else {
                    guard let response = http.httpResponse else { throw URLError(.badServerResponse) }
                    return (data, response, current)
                }
                guard redirects < Self.maxRedirects else {
                    throw APIError.http(status: status, message: "Too many redirects.", url: current)
                }
                let next: URL
                do {
                    next = try GenericPackageRoute.redirect(
                        http.value(forHTTPHeaderField: "Location"), from: current, secrets: secrets)
                } catch {
                    throw APIError.http(status: status, message: "Redirect rejected.", url: current)
                }
                try await Shell.authorize(next)
                if !GenericPackageRoute.sameOrigin(current, next) {
                    // Nothing that could identify the caller crosses origins.
                    request.headerFields = HTTPFields(request.headerFields.filter {
                        [.accept, .userAgent, .contentType].contains($0.name)
                    })
                }
                // URLSession's rules: 303 (and 301/302 after a POST) continue
                // as a GET without the body; 307/308 repeat method and body.
                if request.method != .head,
                   status == 303 || ([301, 302].contains(status) && request.method == .post) {
                    request.method = .get
                    request.headerFields[.contentType] = nil
                    body = nil
                }
                request.url = next
                current = next
                redirects += 1
            }
        }
    }
}

/// One request at a time; the transport awaits each before the next.
final class BoundedResponseDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    enum Outcome {
        case complete(HTTPURLResponse, Data)
        case tooLarge(announced: Int?)
    }

    private struct State {
        var body = Data()
        var response: HTTPURLResponse?
        var tooLarge: Int??
        var errorBodyCut = false
        var completion: CheckedContinuation<Outcome, Error>?
        /// A task that completed before its continuation was stored, e.g.
        /// cancelled before it started.
        var finished: Result<Outcome, Error>?
    }

    private let limit: Int
    private let lock = NSLock()
    private var state = State()

    init(limit: Int) {
        self.limit = limit
    }

    func load(_ request: URLRequest, in session: URLSession) async throws -> Outcome {
        lock.withLock { state = State() }
        let task = session.dataTask(with: request)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                // Cancellation may already have cancelled (and even completed)
                // the task: answer from that instead of waiting for a task
                // that will never call back.
                let early: Result<Outcome, Error>? = lock.withLock {
                    if let finished = state.finished { return finished }
                    if Task.isCancelled { return .failure(CancellationError()) }
                    state.completion = continuation
                    return nil
                }
                if let early {
                    continuation.resume(with: early)
                } else {
                    task.resume()
                }
            }
        } onCancel: {
            task.cancel()
        }
    }

    func urlSession(
        _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
        completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
    ) {
        let http = response as? HTTPURLResponse
        // A HEAD response's Content-Length describes the GET body, not bytes
        // this transfer receives; only what actually arrives counts there.
        let head = dataTask.originalRequest?.httpMethod?.uppercased() == "HEAD"
        let announced = !head && response.expectedContentLength >= 0 ? Int(response.expectedContentLength) : nil
        let refuse = lock.withLock {
            state.response = http
            guard Self.successful(http), let announced, announced > limit else { return false }
            state.tooLarge = .some(announced)
            return true
        }
        completionHandler(refuse ? .cancel : .allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let stop = lock.withLock {
            guard state.tooLarge == nil, !state.errorBodyCut else { return true }
            // Where the response callback did not run, the task still knows it.
            if state.response == nil { state.response = dataTask.response as? HTTPURLResponse }
            let room = limit - state.body.count
            if data.count <= room {
                state.body.append(data)
                return false
            }
            if Self.successful(state.response) {
                state.tooLarge = .some(nil)
            } else {
                // An error body only needs its message: keep what fits.
                state.body.append(data.prefix(max(0, room)))
                state.errorBodyCut = true
            }
            return true
        }
        if stop { dataTask.cancel() }
    }

    func urlSession(
        _ session: URLSession, task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        // The transport authorizes and rebuilds every hop itself.
        completionHandler(nil)
    }

    func urlSession(
        _ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        #if canImport(Security)
        if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust {
            completionHandler(.performDefaultHandling, nil)
            return
        }
        #endif
        // No stored or challenge-driven credentials on any hop.
        completionHandler(.cancelAuthenticationChallenge, nil)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let (continuation, result): (CheckedContinuation<Outcome, Error>?, Result<Outcome, Error>) = lock.withLock {
            let result: Result<Outcome, Error>
            if let announced = state.tooLarge {
                result = .success(.tooLarge(announced: announced))
            } else if let response = state.response ?? task.response as? HTTPURLResponse,
                      error == nil || state.errorBodyCut {
                result = .success(.complete(response, state.body))
            } else {
                result = .failure(error ?? URLError(.badServerResponse))
            }
            let continuation = state.completion
            state.completion = nil
            if continuation == nil { state.finished = result }
            return (continuation, result)
        }
        continuation?.resume(with: result)
    }

    private static func successful(_ response: HTTPURLResponse?) -> Bool {
        response.map { (200..<300).contains($0.statusCode) } ?? false
    }
}
