import Foundation
import ShellKit
import SigstoreKit

/// The live source: the repository's TUF `trusted_root.json`, refreshed at
/// most daily into gh's cache (`<cache dir>/.sigstore/root`) as upstream
/// does. A TUF failure is the verifier's failure, as in gh's
/// `newPublicGoodVerifier` / `newGitHubVerifier`: nothing stands in for
/// the repository's trusted root.
struct TUFTrustedRootSource: TrustedRootSource {
    func trustedRoot(_ repository: TUFRepository) async throws -> TrustedRoot {
        let client: TUFClient
        do {
            client = try await TUFClient.load(options: Self.options(repository, cacheValidity: 1))
        } catch {
            throw AttestationError("failed to create TUF client", error)
        }
        do {
            return try TrustedRoot(json: try await client.target("trusted_root.json"))
        } catch {
            // `root.GetTrustedRoot` for the Public Good instance; the GitHub
            // verifier reads the target without that context.
            guard repository == .publicGood else { throw error }
            throw AttestationError("failed to get trusted root", error)
        }
    }

    /// `DefaultOptionsWithCacheSetting`: gh's cache directory, which
    /// Codespaces can't write to.
    static func options(
        _ repository: TUFRepository, cacheValidity: Int, root: Data? = nil
    ) throws -> TUFClient.Options {
        let cachePath: URL? = Shell.env("CODESPACES") == "true"
            ? nil
            : cacheDirectory().appendingPathComponent(".sigstore", isDirectory: true)
                .appendingPathComponent("root", isDirectory: true)
        return TUFClient.Options(
            repositoryBaseURL: repository.baseURL,
            root: try root ?? repository.embeddedRoot(),
            cachePath: cachePath,
            cacheValidity: cachePath == nil ? 0 : cacheValidity)
    }

    /// go-gh's `config.CacheDir`.
    static func cacheDirectory() -> URL {
        if let xdg = Shell.env("XDG_CACHE_HOME"), !xdg.isEmpty {
            return URL(fileURLWithPath: xdg, isDirectory: true).appendingPathComponent("gh", isDirectory: true)
        }
        #if os(Windows)
        if let local = Shell.env("LocalAppData"), !local.isEmpty {
            return URL(fileURLWithPath: local, isDirectory: true)
                .appendingPathComponent("GitHub CLI", isDirectory: true)
        }
        #endif
        return Shell.homeDirectory.appendingPathComponent(".cache", isDirectory: true)
            .appendingPathComponent("gh", isDirectory: true)
    }
}
