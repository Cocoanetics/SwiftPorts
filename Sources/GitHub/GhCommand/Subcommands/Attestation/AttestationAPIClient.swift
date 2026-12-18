import Foundation
import GitHub
import HTTPTypes
import ShellKit
import SigstoreKit
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// gh's `attestation/api.LiveClient`: attestations for a digest from
/// `GET /repos/{owner}/{repo}/attestations/{digest}` (or `/orgs/{owner}/…`),
/// paged until `limit`, each bundle then read from its `bundle_url`
/// (snappy-compressed protobuf JSON) or, without one, from the response.
struct AttestationAPIClient: Sendable {
    static let defaultLimit = 30
    private static let maxLimitForFlag = 1000
    private static let maxLimitForFetch = 100

    struct FetchParams: Sendable {
        var digest: String
        var limit: Int
        var owner: String = ""
        var predicateType: String = ""
        var repo: String = ""
        var initiator: String = ""
    }

    let api: APIClient
    /// The plain client for `bundle_url` downloads (no GitHub token).
    let session: URLSession
    let logger: AttestationLogger
    /// Pause between retries of 5xx responses (`backoff.ConstantBackOff`).
    var retryInterval: Duration = .milliseconds(200)

    /// The client gh builds for `host`: the authenticated REST client and a
    /// plain session for bundle downloads. Exits 4 without a token.
    static func live(logger: AttestationLogger, host: String?) async throws -> AttestationAPIClient {
        AttestationAPIClient(
            api: try await CommandContext.apiClient(host: host),
            session: URLSession(configuration: .default),
            logger: logger)
    }

    /// `GetByDigest`.
    func attestations(_ params: FetchParams) async throws -> [Attestation] {
        logger.verbosePrintf("Fetching attestations for artifact digest \(params.digest)\n\n")
        let attestations = try await fetchAttestations(params)
        do {
            return try await fetchBundles(attestations)
        } catch {
            throw AttestationError("failed to fetch bundle with URL", error)
        }
    }

    /// `buildRequestURL`: the first page's URL, query encoded like Go's
    /// `url.Values.Encode` (sorted keys, `QueryEscape`d values).
    func requestURL(_ params: FetchParams) async throws -> URL {
        guard !params.digest.isEmpty else { throw AttestationError("digest must be provided") }
        guard params.limit > 0, params.limit <= Self.maxLimitForFlag else {
            throw AttestationError("limit must be greater than 0 and less than or equal to \(Self.maxLimitForFlag)")
        }
        guard !params.repo.isEmpty || !params.owner.isEmpty else {
            throw AttestationError("owner or repo must be provided")
        }
        var path: String
        if !params.repo.isEmpty {
            let parts = params.repo.split(separator: "/", omittingEmptySubsequences: false)
            guard parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty else {
                throw AttestationError("expected the \"[HOST/]OWNER/REPO\" format, got \"\(params.repo)\"")
            }
            path = "repos/\(Self.pathEscape(String(parts[0])))/\(Self.pathEscape(String(parts[1])))"
        } else {
            path = "orgs/\(Self.pathEscape(params.owner))"
        }
        path += "/attestations/\(Self.pathEscape(params.digest))"
        var query = ["per_page=\(min(params.limit, Self.maxLimitForFetch))"]
        if !params.predicateType.isEmpty {
            query.append("predicate_type=\(Self.queryEscape(params.predicateType))")
        }
        let root = await api.configuration.apiRoot.absoluteString
        let base = root.hasSuffix("/") ? root : root + "/"
        guard let url = URL(string: base + path + "?" + query.joined(separator: "&")) else {
            throw AttestationError("invalid attestation request URL")
        }
        return url
    }

    /// `getAttestations`: pages until there are no more or `limit` is met,
    /// keeping only `initiator`'s when one is given.
    private func fetchAttestations(_ params: FetchParams) async throws -> [Attestation] {
        var next: URL? = try await requestURL(params)
        var attestations: [Attestation] = []
        while let pageURL = next, attestations.count < params.limit {
            let response = try await withRetries { try await api.raw(method: .get, path: pageURL.absoluteString) }
            var page: [Attestation]
            do {
                page = try Attestation.page(from: response.body)
            } catch {
                throw AttestationError(AttestationError.text(of: error))
            }
            if !params.initiator.isEmpty {
                page = page.filter { $0.initiator == params.initiator }
            }
            attestations += page
            next = response.nextPageURL
        }
        guard !attestations.isEmpty else { throw AttestationError.noAttestationsFound }
        return Array(attestations.prefix(params.limit))
    }

    /// `fetchBundleFromAttestations`: the result keeps only the bundles.
    private func fetchBundles(_ attestations: [Attestation]) async throws -> [Attestation] {
        var fetched: [Attestation] = []
        for attestation in attestations {
            if attestation.bundle == nil, attestation.bundleURL.isEmpty {
                throw AttestationError("attestation has no bundle or bundle URL")
            }
            if attestation.bundleURL.isEmpty {
                logger.verbosePrintf("Bundle URL is empty. Falling back to bundle field\n\n")
                fetched.append(Attestation(bundle: attestation.bundle))
                continue
            }
            do {
                fetched.append(Attestation(bundle: try await bundle(at: attestation.bundleURL)))
            } catch {
                throw AttestationError("failed to fetch bundle with URL", error)
            }
        }
        return fetched
    }

    /// `getBundle`: download, snappy-decode and parse one bundle; transport
    /// failures and 5xx responses are retried.
    private func bundle(at urlString: String) async throws -> SigstoreBundle {
        logger.verbosePrintf("Fetching attestation bundle with bundle URL\n\n")
        guard let url = URL(string: urlString) else {
            throw AttestationError("request to fetch bundle from URL failed: parse \"\(urlString)\": invalid URL")
        }
        var attempt = 0
        while true {
            do {
                let body = try await download(url)
                let decompressed: Data
                do {
                    decompressed = try Snappy.decode(body)
                } catch {
                    throw Permanent(AttestationError("failed to decompress with snappy", error))
                }
                let bundle: SigstoreBundle
                do {
                    bundle = try SigstoreBundle(json: decompressed)
                } catch {
                    throw Permanent(AttestationError("failed to unmarshal to bundle", error))
                }
                logger.verbosePrintf("Successfully fetched bundle\n\n")
                return bundle
            } catch let permanent as Permanent {
                throw permanent.error
            } catch {
                guard attempt < 3 else { throw error }
                attempt += 1
                try await Task.sleep(for: retryInterval)
            }
        }
    }

    private struct Permanent: Error {
        let error: AttestationError
        init(_ error: AttestationError) { self.error = error }
    }

    private func download(_ url: URL) async throws -> Data {
        try await Shell.authorize(url)
        let request = URLRequest(url: url)
        let (data, status): (Data, Int) = try await withCheckedThrowingContinuation { continuation in
            session.dataTask(with: request) { data, response, error in
                if let error {
                    continuation.resume(throwing: AttestationError(
                        "request to fetch bundle from URL failed: Get \"\(url.absoluteString)\": "
                            + "\(error.localizedDescription)"))
                } else {
                    continuation.resume(returning: (data ?? Data(), (response as? HTTPURLResponse)?.statusCode ?? 0))
                }
            }.resume()
        }
        if (500...599).contains(status) {
            throw AttestationError("attestation bundle with URL \(url.absoluteString) returned status code \(status)")
        }
        return data
    }

    /// Up to three retries of 5xx responses; other errors end at once.
    private func withRetries(_ body: () async throws -> APIResponse) async throws -> APIResponse {
        var attempt = 0
        while true {
            do {
                return try await body()
            } catch let error as APIError {
                if case .http(let status, _, _) = error, (500...599).contains(status), attempt < 3 {
                    attempt += 1
                    try await Task.sleep(for: retryInterval)
                    continue
                }
                throw AttestationError(Self.httpErrorText(error))
            }
        }
    }

    /// gh's `api.HTTPError` text: `HTTP 404: Not Found (<url>)`.
    static func httpErrorText(_ error: APIError) -> String {
        func text(_ status: Int, _ message: String, _ url: URL) -> String {
            message.isEmpty ? "HTTP \(status) (\(url.absoluteString))" : "HTTP \(status): \(message) "
                + "(\(url.absoluteString))"
        }
        switch error {
        case .http(let status, let message, let url): return text(status, message, url)
        case .notFound(let url): return text(404, "Not Found", url)
        case .unauthenticated(let url): return text(401, "Bad credentials", url)
        case .rateLimited(_, _, let retryAfter, let message, let url):
            return text(retryAfter == nil ? 403 : 429, message, url)
        case .transport(let underlying): return underlying.localizedDescription
        case .decoding(let underlying, _): return String(describing: underlying)
        case .unexpectedContentType(let type, let url): return "unexpected content type \(type ?? "") "
            + "(\(url.absoluteString))"
        }
    }

    /// Go's `url.PathEscape`: alphanumerics, `-_.~` and `$&+:=@` stay.
    static func pathEscape(_ segment: String) -> String {
        escape(segment, keeping: "-_.~$&+:=@")
    }

    /// Go's `url.QueryEscape`: alphanumerics and `-_.~` stay, space is `+`.
    static func queryEscape(_ value: String) -> String {
        escape(value, keeping: "-_.~").replacingOccurrences(of: "%20", with: "+")
    }

    private static func escape(_ text: String, keeping unreserved: String) -> String {
        var out = ""
        for byte in text.utf8 {
            let isAlphanumeric = (0x30...0x39).contains(byte) || (0x41...0x5A).contains(byte)
                || (0x61...0x7A).contains(byte)
            if isAlphanumeric || unreserved.utf8.contains(byte) {
                out.unicodeScalars.append(Unicode.Scalar(byte))
            } else {
                out += String(format: "%%%02X", byte)
            }
        }
        return out
    }
}
