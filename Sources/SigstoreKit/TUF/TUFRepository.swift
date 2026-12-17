import Foundation

/// A TUF repository that publishes Sigstore trusted roots, with the
/// `root.json` trust anchor and the last `trusted_root.json` it delivered
/// bundled as resources.
///
/// The anchors are the ones upstream embeds — sigstore-go v1.4.0's root
/// for the Public Good instance and gh's root for GitHub's instance —
/// so updates walk the same root rotations. The bundled trusted roots are
/// the TUF targets at the time of packaging, verified through those
/// anchors; they stand in when the repository cannot be reached.
public struct TUFRepository: Sendable, Equatable {
    public let baseURL: String
    private let resourceName: String

    /// Sigstore's Public Good instance.
    public static let publicGood = TUFRepository(
        baseURL: "https://tuf-repo-cdn.sigstore.dev", resourceName: "tuf-repo-cdn.sigstore.dev")

    /// GitHub's Sigstore instance (private repositories, GitHub-signed
    /// release attestations).
    public static let gitHub = TUFRepository(
        baseURL: "https://tuf-repo.github.com", resourceName: "tuf-repo.github.com")

    /// A custom mirror (`gh attestation trusted-root --tuf-url`).
    public init(baseURL: String) {
        self.init(baseURL: baseURL, resourceName: "")
    }

    private init(baseURL: String, resourceName: String) {
        self.baseURL = baseURL
        self.resourceName = resourceName
    }

    /// The embedded `root.json`.
    public func embeddedRoot() throws -> Data {
        try resource(resourceName + ".root")
    }

    /// The bundled `trusted_root.json`.
    public func bundledTrustedRoot() throws -> Data {
        try resource(resourceName + ".trusted_root")
    }

    private func resource(_ name: String) throws -> Data {
        guard !resourceName.isEmpty, let url = Bundle.module.url(forResource: name, withExtension: "json") else {
            throw SigstoreError("no bundled \(name).json for \(baseURL)")
        }
        return try Data(contentsOf: url)
    }
}
