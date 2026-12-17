import Foundation
import SigstoreKit

/// Fixtures under `Tests/SigstoreKitTests/Fixtures/`, recorded on
/// 2026-12-17: the Sigstore bundle GitHub stored for Post v1.12.0's
/// `post-1.12.0-macos.zip`, the TUF repositories' metadata, and gh's own
/// GitHub-signed release bundle (an RFC 3161 vector).
enum SigstoreFixtures {
    /// SHA-256 of `post-1.12.0-macos.zip` (Cocoanetics/Post v1.12.0).
    static let postDigestHex = "0d96f2d479f721b3035759e5092c131b3568b67b7d442daedbb1b9f65b60e6f5"

    static var postDigest: Data {
        var bytes = [UInt8]()
        var index = postDigestHex.startIndex
        while index < postDigestHex.endIndex {
            let next = postDigestHex.index(index, offsetBy: 2)
            bytes.append(UInt8(postDigestHex[index..<next], radix: 16)!)
            index = next
        }
        return Data(bytes)
    }

    /// When the Post fixture's Rekor entry was integrated plus a few days:
    /// a reference time at which the recorded TUF metadata is current.
    static let recordedAt = Date(timeIntervalSince1970: 1_797_500_916 + 86_400)

    static func data(_ path: String) throws -> Data {
        guard let base = Bundle.module.url(forResource: "Fixtures", withExtension: nil) else {
            throw SigstoreError("Fixtures directory missing from the test bundle")
        }
        return try Data(contentsOf: base.appendingPathComponent(path))
    }

    static func postBundleJSON() throws -> Data {
        try data("post-1.12.0-macos.zip.sigstore.json")
    }

    static func postBundle() throws -> SigstoreBundle {
        try SigstoreBundle(json: postBundleJSON())
    }

    /// The `trusted_root.json` target each recorded TUF repository serves.
    static func publicGoodTrustedRootJSON() throws -> Data {
        try data("tuf/tuf-repo-cdn.sigstore.dev/targets/"
            + "6494e21ea73fa7ee769f85f57d5a3e6a08725eae1e38c755fc3517c9e6bc0b66.trusted_root.json")
    }

    static func gitHubTrustedRootJSON() throws -> Data {
        try data("tuf/tuf-repo.github.com/targets/"
            + "4e8b69449ee442962b292ec1826d30d88b38790a2c4a2c9df4ca1bffdfbd1d61.trusted_root.json")
    }

    static func publicGoodTrustedRoot() throws -> TrustedRoot {
        try TrustedRoot(json: publicGoodTrustedRootJSON())
    }

    static func gitHubTrustedRoot() throws -> TrustedRoot {
        try TrustedRoot(json: gitHubTrustedRootJSON())
    }

    /// The identity gh enforces for `-R Cocoanetics/Post`.
    static func postIdentity(
        sanRegex: String = #"(?i)^https://github\.com/Cocoanetics/Post/"#
    ) throws -> CertificateIdentity {
        try CertificateIdentity(
            subjectAlternativeName: "", subjectAlternativeNameRegexp: sanRegex,
            issuer: "", issuerRegexp: ".*", extensions: FulcioExtensions())
    }

    static func postPolicy(
        digest: Data = postDigest, identity: CertificateIdentity? = nil
    ) throws -> VerificationPolicy {
        VerificationPolicy(
            artifactDigestAlgorithm: "sha256", artifactDigest: digest,
            certificateIdentity: try identity ?? postIdentity())
    }

    /// The bundle with the value at `path` replaced.
    static func tamperedPostBundle(at path: [Any], _ transform: (Any) -> Any) throws -> SigstoreBundle {
        let object = JSONEdit.update(try JSONSerialization.jsonObject(with: postBundleJSON()), at: path, transform)
        return try SigstoreBundle(json: JSONSerialization.data(withJSONObject: object))
    }
}

/// Edits a `JSONSerialization` object at a path of keys and indices.
enum JSONEdit {
    static func update(_ value: Any, at path: [Any], _ transform: (Any) -> Any) -> Any {
        guard let head = path.first else { return transform(value) }
        let rest = Array(path.dropFirst())
        if let key = head as? String, var object = value as? [String: Any], let child = object[key] {
            object[key] = update(child, at: rest, transform)
            return object
        }
        if let index = head as? Int, var array = value as? [Any], array.indices.contains(index) {
            array[index] = update(array[index], at: rest, transform)
            return array
        }
        return value
    }

    /// A base64 string with one bit of byte `index` flipped (negative
    /// indices count from the end).
    static func flipBit(_ value: Any, byte index: Int) -> Any {
        guard let text = value as? String, var data = Data(base64Encoded: text) else { return value }
        data[index >= 0 ? index : data.count + index] ^= 0x01
        return data.base64EncodedString()
    }
}
