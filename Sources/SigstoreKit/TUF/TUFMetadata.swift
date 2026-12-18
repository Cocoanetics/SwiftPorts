import Crypto
import Foundation
import SwiftASN1
import X509

/// One signed TUF metadata document (`root`, `timestamp`, `snapshot` or
/// `targets`), as go-tuf v2 reads it.
struct TUFMetadata {
    let raw: Data
    let signed: JSONValue
    let signatures: [(keyID: String, signature: Data)]
    let type: String
    let version: Int64
    let expires: Date

    struct FileInfo {
        var version: Int64
        var length: Int64
        var hashes: [String: Data]

        /// `VerifyLengthHashes`: a non-zero length must match, and every listed
        /// SHA-256 / SHA-512 hash.
        func verify(_ data: Data) throws {
            if length != 0, Int64(data.count) != length {
                throw SigstoreError("tuf: length verification failed - expected \(length), got \(data.count)")
            }
            for (algorithm, expected) in hashes {
                let actual: Data
                switch algorithm {
                case "sha256": actual = Data(SHA256.hash(data: data))
                case "sha512": actual = Data(SHA512.hash(data: data))
                default: throw SigstoreError("tuf: hash verification failed - unknown hashing algorithm - \(algorithm)")
                }
                guard actual == expected else {
                    throw SigstoreError("tuf: hash verification failed - mismatch for algorithm \(algorithm)")
                }
            }
        }
    }

    struct Role {
        var keyIDs: [String]
        var threshold: Int
    }

    init(_ data: Data, expectedType: String) throws {
        raw = data
        let document = try JSONValue.parse(data)
        guard let signed = document["signed"], signed.objectValue != nil,
              let signatureList = document["signatures"]?.arrayValue
        else { throw SigstoreError("tuf: \(expectedType) metadata is malformed") }
        self.signed = signed
        signatures = signatureList.compactMap { entry in
            guard let keyID = entry["keyid"]?.stringValue, let sig = entry["sig"]?.stringValue else { return nil }
            return (keyID, Data(hex: sig) ?? Data())
        }
        guard let type = signed["_type"]?.stringValue else { throw SigstoreError("tuf: metadata has no _type") }
        guard type == expectedType else {
            throw SigstoreError("tuf: expected metadata type \(expectedType), got - \(type)")
        }
        self.type = type
        guard case .number(let versionText)? = signed["version"], let version = Int64(versionText) else {
            throw SigstoreError("tuf: \(type) metadata has no version")
        }
        self.version = version
        guard let expiresText = signed["expires"]?.stringValue, let expires = RFC3339.date(from: expiresText) else {
            throw SigstoreError("tuf: \(type) metadata has no valid expiry")
        }
        self.expires = expires
    }

    /// `IsExpired`: at or past the expiry time.
    func isExpired(at reference: Date) -> Bool {
        reference >= expires
    }

    // MARK: root

    var consistentSnapshot: Bool {
        if case .bool(let value)? = signed["consistent_snapshot"] { return value }
        return false
    }

    func role(_ name: String) -> Role? {
        guard let role = signed["roles"]?[name], let keyIDs = role["keyids"]?.arrayValue,
              case .number(let threshold)? = role["threshold"], let count = Int(threshold)
        else { return nil }
        return Role(keyIDs: keyIDs.compactMap(\.stringValue), threshold: count)
    }

    /// `VerifyDelegate` from root: at least `threshold` of the role's keys
    /// signed the canonical form of `delegate.signed`.
    func verifyDelegate(_ roleName: String, _ delegate: TUFMetadata) throws {
        guard let role = role(roleName) else { throw SigstoreError("tuf: no delegation found for \(roleName)") }
        guard let keys = signed["keys"]?.objectValue else { throw SigstoreError("tuf: root has no keys") }
        let payload = Data(try delegate.signed.canonicalText().utf8)
        var signingKeys: Set<String> = []
        for keyID in role.keyIDs {
            guard let key = keys[keyID] else { continue }
            for signature in delegate.signatures where signature.keyID == keyID {
                if Self.verify(signature.signature, over: payload, key: key) {
                    signingKeys.insert(keyID)
                }
            }
        }
        guard signingKeys.count >= role.threshold else {
            throw SigstoreError(
                "tuf: Verifying \(roleName) failed, not enough signatures, got \(signingKeys.count), want "
                    + "\(role.threshold)")
        }
    }

    /// Signature check for the TUF key types Sigstore and GitHub use:
    /// ECDSA P-256/P-384 (PEM or hex SPKI) and Ed25519 (hex).
    private static func verify(_ signature: Data, over payload: Data, key: JSONValue) -> Bool {
        guard let keyType = key["keytype"]?.stringValue, let scheme = key["scheme"]?.stringValue,
              let publicText = key["keyval"]?["public"]?.stringValue
        else { return false }
        switch (keyType, scheme) {
        case ("ed25519", "ed25519"):
            guard let raw = Data(hex: publicText),
                  let publicKey = try? Curve25519.Signing.PublicKey(rawRepresentation: raw)
            else {
                return false
            }
            return publicKey.isValidSignature(signature, for: payload)
        case ("ecdsa", "ecdsa-sha2-nistp256"), ("ecdsa-sha2-nistp256", "ecdsa-sha2-nistp256"),
             ("ecdsa", "ecdsa-sha2-nistp384"), ("ecdsa-sha2-nistp384", "ecdsa-sha2-nistp384"):
            let der: [UInt8]
            if let document = try? PEMDocument(pemString: publicText) {
                der = document.derBytes
            } else if let raw = Data(hex: publicText) {
                der = [UInt8](raw)
            } else {
                return false
            }
            guard let publicKey = try? Certificate.PublicKey(derEncoded: der) else { return false }
            let algorithm: Certificate.SignatureAlgorithm =
                scheme.hasSuffix("384") ? .ecdsaWithSHA384 : .ecdsaWithSHA256
            return publicKey.isValidSignature(signature, for: payload, signatureAlgorithm: algorithm)
        default:
            return false
        }
    }

    // MARK: timestamp / snapshot

    /// An entry of `meta` (`snapshot.json`, `targets.json`, …).
    func meta(_ name: String) -> FileInfo? {
        guard let entry = signed["meta"]?[name], case .number(let versionText)? = entry["version"],
              let version = Int64(versionText)
        else { return nil }
        var length: Int64 = 0
        if case .number(let lengthText)? = entry["length"] { length = Int64(lengthText) ?? 0 }
        var hashes: [String: Data] = [:]
        for (algorithm, value) in entry["hashes"]?.objectValue ?? [:] {
            hashes[algorithm] = value.stringValue.flatMap { Data(hex: $0) }
        }
        return FileInfo(version: version, length: length, hashes: hashes)
    }

    var metaNames: [String] {
        Array(signed["meta"]?.objectValue?.keys ?? [:].keys)
    }

    // MARK: targets

    /// A top-level target's length and hashes.
    func target(_ name: String) -> FileInfo? {
        guard let entry = signed["targets"]?[name], case .number(let lengthText)? = entry["length"],
              let length = Int64(lengthText)
        else { return nil }
        var hashes: [String: Data] = [:]
        for (algorithm, value) in entry["hashes"]?.objectValue ?? [:] {
            hashes[algorithm] = value.stringValue.flatMap { Data(hex: $0) }
        }
        return FileInfo(version: 0, length: length, hashes: hashes)
    }
}
