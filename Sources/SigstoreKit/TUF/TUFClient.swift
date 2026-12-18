import Foundation
import ShellKit
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// A TUF client for Sigstore's trusted-root repositories — sigstore-go's
/// `tuf.Client` over go-tuf v2's updater.
///
/// The trust anchor is always the `root.json` handed in. ``load(options:)``
/// either reuses metadata cached on disk (when it is younger than the
/// cache validity and still verifies from that root) or runs TUF's update
/// workflow: root rotation, then timestamp, snapshot and targets, each
/// signed by the current root's keys and checked for rollback and expiry.
/// Targets are downloaded by their hash-prefixed name and checked against
/// their length and hashes.
public struct TUFClient: Sendable {
    /// Downloads `url`, failing beyond `maxLength` bytes. Throws
    /// ``TUFFetchError`` for HTTP failures.
    public typealias Fetcher = @Sendable (_ url: URL, _ maxLength: Int) async throws -> Data

    public struct Options: Sendable {
        /// e.g. `https://tuf-repo-cdn.sigstore.dev`.
        public var repositoryBaseURL: String
        /// The trusted `root.json` the update starts from.
        public var root: Data
        /// Where metadata and targets are cached; nil disables the cache.
        public var cachePath: URL?
        /// Days a refresh stays valid before the next one; 0 always refreshes.
        public var cacheValidity: Int
        public var fetcher: Fetcher
        /// Reference time for expiry checks.
        public var now: @Sendable () -> Date

        public init(
            repositoryBaseURL: String,
            root: Data,
            cachePath: URL?,
            cacheValidity: Int,
            fetcher: @escaping Fetcher = TUFClient.urlSessionFetcher,
            now: @escaping @Sendable () -> Date = { Date() }
        ) {
            self.repositoryBaseURL = repositoryBaseURL
            self.root = root
            self.cachePath = cachePath
            self.cacheValidity = cacheValidity
            self.fetcher = fetcher
            self.now = now
        }
    }

    /// An HTTP failure while fetching TUF metadata or a target.
    public struct TUFFetchError: Error, Sendable, CustomStringConvertible {
        public let url: URL
        public let statusCode: Int
        public var description: String { "failed to download \(url.absoluteString), http status code: \(statusCode)" }

        public init(url: URL, statusCode: Int) {
            self.url = url
            self.statusCode = statusCode
        }
    }

    public let options: Options
    private let root: TUFMetadata
    private let targets: TUFMetadata

    static let maxRootRotations: Int64 = 256
    static let rootMaxLength = 512_000
    static let timestampMaxLength = 16_384
    static let snapshotMaxLength = 2_000_000
    static let targetsMaxLength = 5_000_000

    /// `tuf.New`: cached metadata when fresh and valid, otherwise a full
    /// update from the repository.
    public static func load(options: Options) async throws -> TUFClient {
        let directory = options.cachePath?
            .appendingPathComponent(urlToPath(options.repositoryBaseURL), isDirectory: true)
        if options.cacheValidity > 0, let directory,
           let lastRefresh = await lastRefresh(options),
           options.now() < lastRefresh.addingTimeInterval(TimeInterval(options.cacheValidity) * 86_400) {
            var local = try Updater(root: TUFMetadata(options.root, expectedType: "root"), now: options.now())
            if let refreshed = try? await local.localRefresh(directory: directory) {
                return TUFClient(options: options, root: local.root, targets: refreshed)
            }
        }
        var updater = try Updater(root: TUFMetadata(options.root, expectedType: "root"), now: options.now())
        let targets = try await updater.onlineRefresh(options: options, directory: directory)
        if let path = options.cachePath {
            await persistLastRefresh(options.now(), options: options, cachePath: path)
        }
        return TUFClient(options: options, root: updater.root, targets: targets)
    }

    /// `GetTarget`: the cached copy when its length and hashes match,
    /// otherwise a download of `targets/<sha256>.<name>`.
    public func target(_ name: String) async throws -> Data {
        guard let info = targets.target(name) else {
            throw SigstoreError("getting info for target \"\(name)\": target \(name) not found")
        }
        let directory = options.cachePath?
            .appendingPathComponent(Self.urlToPath(options.repositoryBaseURL), isDirectory: true)
            .appendingPathComponent("targets", isDirectory: true)
        if let directory {
            let file = directory.appendingPathComponent(name)
            if (try? await Shell.authorize(file)) != nil, let cached = try? Data(contentsOf: file),
               (try? info.verify(cached)) != nil {
                return cached
            }
        }
        var fileName = name
        if root.consistentSnapshot, let hash = info.hashes["sha256"] ?? info.hashes.values.first {
            fileName = hash.hexString + "." + name
        }
        let url = URL(string: options.repositoryBaseURL + "/targets/" + fileName)!
        let data: Data
        do {
            data = try await options.fetcher(url, Int(info.length))
            try info.verify(data)
        } catch {
            throw SigstoreError("failed to download target file \(name)", error)
        }
        if let directory {
            await Self.write(data, to: directory.appendingPathComponent(name))
        }
        return data
    }

    /// sigstore-go's `URLToPath`: the URL without scheme, `/` and `:` as
    /// `-`, lowercased.
    public static func urlToPath(_ url: String) -> String {
        var path = url
        for scheme in ["https://", "http://"] where path.hasPrefix(scheme) {
            path.removeFirst(scheme.count)
        }
        return path.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-").lowercased()
    }

    // MARK: cache bookkeeping

    private static func configURL(_ options: Options, cachePath: URL) -> URL {
        cachePath.appendingPathComponent(urlToPath(options.repositoryBaseURL) + ".json")
    }

    private static func lastRefresh(_ options: Options) async -> Date? {
        guard let cachePath = options.cachePath else { return nil }
        let url = configURL(options, cachePath: cachePath)
        guard (try? await Shell.authorize(url)) != nil, let data = try? Data(contentsOf: url),
              let text = (try? JSONValue.parse(data))?["lastTimestamp"]?.stringValue
        else { return nil }
        return RFC3339.date(from: text)
    }

    private static func persistLastRefresh(_ date: Date, options: Options, cachePath: URL) async {
        let text = "{\"lastTimestamp\":\"\(RFC3339.goString(date))\"}"
        await write(Data(text.utf8), to: configURL(options, cachePath: cachePath))
    }

    /// Best-effort cache write; a failure never fails verification.
    static func write(_ data: Data, to url: URL) async {
        guard (try? await Shell.authorize(url)) != nil else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }

    /// The default fetcher: an HTTP GET through `URLSession`, gated by the
    /// shell sandbox.
    public static let urlSessionFetcher: Fetcher = { url, maxLength in
        try await Shell.authorize(url)
        var request = URLRequest(url: url)
        request.timeoutInterval = 30
        let (data, status): (Data, Int) = try await withCheckedThrowingContinuation { continuation in
            // A session per request: corelibs Foundation has no shared one.
            URLSession(configuration: .default).dataTask(with: request) { data, response, error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume(returning: (data ?? Data(), (response as? HTTPURLResponse)?.statusCode ?? 0))
                }
            }.resume()
        }
        guard (200..<300).contains(status) else { throw TUFFetchError(url: url, statusCode: status) }
        guard maxLength <= 0 || data.count <= maxLength else {
            throw SigstoreError("download failed for \(url.absoluteString), length \(data.count) is larger than "
                + "expected \(maxLength)")
        }
        return data
    }
}
