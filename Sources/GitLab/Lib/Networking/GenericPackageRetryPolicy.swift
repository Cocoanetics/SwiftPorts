import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

struct GenericPackageRetryPolicy: Sendable {
    var now: @Sendable () -> Date = { Date() }
    var random: @Sendable () -> Double = { Double.random(in: 0...1) }
    var sleep: @Sendable (TimeInterval) async throws -> Void = { delay in
        try await Task.sleep(for: .seconds(delay))
    }

    static func transient(_ error: Error) -> Bool {
        let error = error as NSError
        guard error.domain == NSURLErrorDomain else { return false }
        return [URLError.timedOut, .networkConnectionLost, .cannotFindHost,
                .dnsLookupFailed, .cannotConnectToHost, .notConnectedToInternet]
            .contains { $0.rawValue == error.code }
    }

    static func transient(status: Int) -> Bool {
        status == 429 || ((500...599).contains(status) && status != 501)
    }

    func delay(attempt: Int, response: HTTPURLResponse?) -> TimeInterval? {
        let random = min(1, max(0, random()))
        // client-go retryHTTPBackoff uses 700–900ms linear jitter for service
        // interruptions; rateLimitBackoff uses 100ms exponential fallback and
        // up to 300ms additive jitter. The attempt count also bounds these waits.
        guard response?.statusCode == 429 else { return (0.7 + 0.2 * random) * Double(attempt + 1) }
        let jitter = 0.3 * random
        let now = now()
        var required: [Double] = []
        if let reset = response?.value(forHTTPHeaderField: "RateLimit-Reset"), let epoch = Double(reset) {
            if epoch == .infinity { return nil }
            if epoch.isFinite && epoch >= 0 {
                required.append(max(0, epoch - now.timeIntervalSince1970))
            }
        }
        if let value = response?.value(forHTTPHeaderField: "Retry-After") {
            if Double(value) == .infinity { return nil }
            if let seconds = Double(value), seconds.isFinite, seconds >= 0 {
                required.append(seconds)
            } else {
                let formatter = DateFormatter()
                formatter.locale = Locale(identifier: "en_US_POSIX")
                formatter.timeZone = TimeZone(secondsFromGMT: 0)
                formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
                if let date = formatter.date(from: value) {
                    required.append(max(0, date.timeIntervalSince(now)))
                } else if value.allSatisfy({ $0.isNumber }) && !value.isEmpty {
                    // A numeric value too large to represent is not permission to retry early.
                    return nil
                }
            }
        }
        let minimum = required.isEmpty ? 0.1 * pow(2, Double(attempt)) : max(0.1, required.max() ?? 0)
        let delay = minimum + jitter
        return delay.isFinite && delay <= 30 ? delay : nil
    }
}
