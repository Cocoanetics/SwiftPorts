#if !os(Android)
import Foundation
import SigstoreKit
@testable import GhCommand

/// Upstream gh's public OCI integration example, recorded from ghcr.io on
/// 2026-12-18. Strings preserve the bytes covered by the registry digests.
struct RecordedOCIArtifact: Decodable, Sendable {
    let reference: String
    let digest: String
    let subject: String
    let index: String
    let referrer: String
    let bundle: String

    static func load() throws -> RecordedOCIArtifact {
        try JSONDecoder().decode(Self.self, from: FixtureLoader.data("attestation_oci_policy_controller"))
    }

    var artifact: DigestedArtifact {
        DigestedArtifact(url: "oci://" + reference, digest: String(digest.dropFirst(7)), algorithm: "sha256")
    }

    var referrerDigest: String {
        get throws { try OCIRegistryClient.hash(Data(referrer.utf8), algorithm: "sha256") }
    }

    var bundleDigest: String {
        get throws { try OCIRegistryClient.hash(Data(bundle.utf8), algorithm: "sha256") }
    }

    /// Rebuild the registry's content addresses after altering bundle bytes,
    /// so tests reach Sigstore validation rather than failing the blob hash.
    func replacingBundle(_ replacement: String) throws -> RecordedOCIArtifact {
        let bundleHash = try OCIRegistryClient.hash(Data(replacement.utf8), algorithm: "sha256")
        let manifestObject = JSONEdit.update(
            try JSONSerialization.jsonObject(with: Data(referrer.utf8)), at: ["layers", 0, "digest"]
        ) { _ in bundleHash }
        let resized = JSONEdit.update(manifestObject, at: ["layers", 0, "size"]) { _ in replacement.utf8.count }
        let manifest = try JSONSerialization.data(withJSONObject: resized, options: [.sortedKeys])
        let manifestHash = try OCIRegistryClient.hash(manifest, algorithm: "sha256")
        let indexObject = JSONEdit.update(
            try JSONSerialization.jsonObject(with: Data(index.utf8)), at: ["manifests", 0, "digest"]
        ) { _ in manifestHash }
        let indexResized = JSONEdit.update(indexObject, at: ["manifests", 0, "size"]) { _ in manifest.count }
        let indexBytes = try JSONSerialization.data(withJSONObject: indexResized, options: [.sortedKeys])
        return RecordedOCIArtifact(reference: reference, digest: digest, subject: subject,
                                   index: String(decoding: indexBytes, as: UTF8.self),
                                   referrer: String(decoding: manifest, as: UTF8.self), bundle: replacement)
    }
}
#endif
