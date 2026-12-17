import Foundation
import Testing
@testable import SigstoreKit

/// The TUF update workflow against recorded copies of both repositories,
/// starting from the roots upstream embeds (Public Good v14 → v16,
/// GitHub v3 → v10).
@Suite struct TUFClientTests {
    final class Requests: @unchecked Sendable {
        private let lock = NSLock()
        private var urls: [String] = []
        func append(_ url: URL) { lock.withLock { urls.append(url.absoluteString) } }
        var all: [String] { lock.withLock { urls } }
    }

    /// Serves `Fixtures/tuf/<host>/…`; anything missing is a 404.
    private static func fetcher(
        _ host: String, requests: Requests, tamper: (@Sendable (String, Data) -> Data)? = nil
    ) -> TUFClient.Fetcher {
        { url, _ in
            requests.append(url)
            let path = url.path.hasPrefix("/") ? String(url.path.dropFirst()) : url.path
            guard let data = try? SigstoreFixtures.data("tuf/\(host)/\(path)") else {
                throw TUFClient.TUFFetchError(url: url, statusCode: 404)
            }
            return tamper?(path, data) ?? data
        }
    }

    private static func options(
        _ repository: TUFRepository, host: String, cache: URL?, validity: Int, requests: Requests,
        tamper: (@Sendable (String, Data) -> Data)? = nil
    ) throws -> TUFClient.Options {
        TUFClient.Options(
            repositoryBaseURL: repository.baseURL, root: try repository.embeddedRoot(), cachePath: cache,
            cacheValidity: validity, fetcher: fetcher(host, requests: requests, tamper: tamper),
            now: { SigstoreFixtures.recordedAt })
    }

    @Test func updatesPublicGoodFromEmbeddedRoot() async throws {
        let requests = Requests()
        let client = try await TUFClient.load(options: Self.options(
            .publicGood, host: "tuf-repo-cdn.sigstore.dev", cache: nil, validity: 0, requests: requests))
        let target = try await client.target("trusted_root.json")
        #expect(target == (try TUFRepository.publicGood.bundledTrustedRoot()))
        #expect(requests.all == [
            "https://tuf-repo-cdn.sigstore.dev/15.root.json",
            "https://tuf-repo-cdn.sigstore.dev/16.root.json",
            "https://tuf-repo-cdn.sigstore.dev/17.root.json",
            "https://tuf-repo-cdn.sigstore.dev/timestamp.json",
            "https://tuf-repo-cdn.sigstore.dev/166.snapshot.json",
            "https://tuf-repo-cdn.sigstore.dev/14.targets.json",
            "https://tuf-repo-cdn.sigstore.dev/targets/"
                + "6494e21ea73fa7ee769f85f57d5a3e6a08725eae1e38c755fc3517c9e6bc0b66.trusted_root.json"
        ])
        _ = try TrustedRoot(json: target)
    }

    @Test func updatesGitHubFromEmbeddedRoot() async throws {
        let requests = Requests()
        let client = try await TUFClient.load(options: Self.options(
            .gitHub, host: "tuf-repo.github.com", cache: nil, validity: 0, requests: requests))
        #expect(try await client.target("trusted_root.json") == (try TUFRepository.gitHub.bundledTrustedRoot()))
        #expect(requests.all.filter { $0.hasSuffix(".root.json") }.count == 8)  // v4…v10, then a 404
        await #expect(throws: SigstoreError.self) { _ = try await client.target("missing.json") }
    }

    @Test func rejectsTamperedSnapshot() async throws {
        let options = try Self.options(
            .publicGood, host: "tuf-repo-cdn.sigstore.dev", cache: nil, validity: 0, requests: Requests(),
            tamper: { path, data in
                path.hasSuffix("snapshot.json")
                    ? Data(String(decoding: data, as: UTF8.self)
                        .replacingOccurrences(of: "\"version\": 166", with: "\"version\": 167").utf8)
                    : data
            })
        await #expect(throws: (any Error).self) { _ = try await TUFClient.load(options: options) }
    }

    @Test func rejectsTamperedTarget() async throws {
        let options = try Self.options(
            .publicGood, host: "tuf-repo-cdn.sigstore.dev", cache: nil, validity: 0, requests: Requests(),
            tamper: { path, data in path.hasPrefix("targets/") ? data + Data(" ".utf8) : data })
        let client = try await TUFClient.load(options: options)
        await #expect(throws: SigstoreError.self) { _ = try await client.target("trusted_root.json") }
    }

    @Test func rejectsExpiredMetadata() async throws {
        var options = try Self.options(
            .publicGood, host: "tuf-repo-cdn.sigstore.dev", cache: nil, validity: 0, requests: Requests())
        options.now = { Date(timeIntervalSince1970: 1_900_000_000) }  // 2030
        await #expect(throws: SigstoreError.self) { _ = try await TUFClient.load(options: options) }
    }

    /// A fresh cache answers without the network; a stale one refreshes.
    @Test func reusesFreshCache() async throws {
        let cache = FileManager.default.temporaryDirectory.appendingPathComponent("tuf-cache-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: cache) }
        let first = Requests()
        let client = try await TUFClient.load(options: Self.options(
            .gitHub, host: "tuf-repo.github.com", cache: cache, validity: 1, requests: first))
        _ = try await client.target("trusted_root.json")
        #expect(FileManager.default.fileExists(atPath: cache.appendingPathComponent("tuf-repo.github.com.json").path))
        #expect(FileManager.default.fileExists(
            atPath: cache.appendingPathComponent("tuf-repo.github.com/targets/trusted_root.json").path))

        // The embedded GitHub root (v3) expired in 2025, so like upstream
        // the cached metadata can't be trusted from it: a full refresh runs.
        let second = Requests()
        let again = try await TUFClient.load(options: Self.options(
            .gitHub, host: "tuf-repo.github.com", cache: cache, validity: 1, requests: second))
        #expect(second.all.contains("https://tuf-repo.github.com/timestamp.json"))
        #expect(try await again.target("trusted_root.json") == (try TUFRepository.gitHub.bundledTrustedRoot()))
        #expect(!second.all.contains { $0.contains("/targets/") })
    }

    @Test func urlToPathMatchesSigstoreGo() {
        #expect(TUFClient.urlToPath("https://tuf-repo-cdn.sigstore.dev") == "tuf-repo-cdn.sigstore.dev")
        #expect(TUFClient.urlToPath("https://GitHub.github.com/prod-tuf-root") == "github.github.com-prod-tuf-root")
        #expect(TUFClient.urlToPath("http://localhost:8080/tuf") == "localhost-8080-tuf")
    }
}
