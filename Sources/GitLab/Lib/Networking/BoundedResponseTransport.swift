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
/// proxies), not its delegate. Redirects return here instead of being followed
/// by Foundation, so every hop is authorized again, and a hop to another
/// origin no longer carries the token.
struct BoundedResponseTransport: Sendable {
    let sessionConfiguration: URLSessionConfiguration
    static let maxRedirects = 5

    func transfer(
        _ request: HTTPRequest, body: Data?, limit: Int, token: String?
    ) async throws -> (data: Data, response: HTTPResponse, url: URL) {
        let delegate = BoundedResponseDelegate(limit: max(0, limit))
        let session = URLSession(configuration: sessionConfiguration, delegate: delegate, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        guard var current = request.url else { throw URLError(.badURL) }
        var request = request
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
                guard body == nil, [301, 302, 303, 307, 308].contains(status) else {
                    guard let response = http.httpResponse else { throw URLError(.badServerResponse) }
                    return (data, response, current)
                }
                guard redirects < Self.maxRedirects else {
                    throw APIError.http(status: status, message: "Too many redirects.", url: current)
                }
                let next: URL
                do {
                    next = try GenericPackageRoute.redirect(
                        http.value(forHTTPHeaderField: "Location"), from: current,
                        secrets: [token].compactMap { $0 })
                } catch {
                    throw APIError.http(status: status, message: "Redirect rejected.", url: current)
                }
                try await Shell.authorize(next)
                if !GenericPackageRoute.sameOrigin(current, next) {
                    request.headerFields[.authorization] = nil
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
        var tooLarge: Int?? = nil
        var errorBodyCut = false
        var completion: CheckedContinuation<Outcome, Error>?
    }

    private let limit: Int
    private let lock = NSLock()
    private var state = State()

    init(limit: Int) {
        self.limit = limit
    }

    func load(_ request: URLRequest, in session: URLSession) async throws -> Outcome {
        let task = session.dataTask(with: request)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                lock.withLock { state = State(completion: continuation) }
                task.resume()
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

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let (continuation, result): (CheckedContinuation<Outcome, Error>?, Result<Outcome, Error>) = lock.withLock {
            defer { state.completion = nil }
            if let announced = state.tooLarge {
                return (state.completion, .success(.tooLarge(announced: announced)))
            }
            let response = state.response ?? task.response as? HTTPURLResponse
            if let response, error == nil || state.errorBodyCut {
                return (state.completion, .success(.complete(response, state.body)))
            }
            return (state.completion, .failure(error ?? URLError(.badServerResponse)))
        }
        continuation?.resume(with: result)
    }

    private static func successful(_ response: HTTPURLResponse?) -> Bool {
        response.map { (200..<300).contains($0.statusCode) } ?? false
    }
}
