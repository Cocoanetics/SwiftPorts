import Foundation

/// The canonicalized body of a Rekor v1 entry, reduced to what
/// verification compares against the bundle: the signature, the signing
/// certificate or key, and the digest that was logged.
///
/// The kinds sigstore-go validates: `dsse` 0.0.1 and `intoto` 0.0.2 (DSSE
/// attestations) and `hashedrekord` 0.0.1 (message signatures). Rekor v2
/// (`rekor-tiles`) entries are not supported.
public struct RekorEntryBody: Sendable, Equatable {
    public let kind: String
    public let apiVersion: String
    /// The first signature's bytes.
    public let signature: Data
    /// The first signature's verifier: a PEM certificate or public key.
    public let verifierPEM: String
    /// The logged DSSE payload hash (`dsse`, `intoto`).
    public let payloadHash: Data?
    /// The logged artifact digest and algorithm (`hashedrekord`).
    public let artifactDigest: (algorithm: String, digest: Data)?

    public static func == (lhs: RekorEntryBody, rhs: RekorEntryBody) -> Bool {
        lhs.kind == rhs.kind && lhs.apiVersion == rhs.apiVersion && lhs.signature == rhs.signature
            && lhs.verifierPEM == rhs.verifierPEM && lhs.payloadHash == rhs.payloadHash
            && lhs.artifactDigest?.algorithm == rhs.artifactDigest?.algorithm
            && lhs.artifactDigest?.digest == rhs.artifactDigest?.digest
    }

    init(canonicalizedBody: Data) throws {
        let json = try JSONValue.parse(canonicalizedBody)
        guard let kind = json["kind"]?.stringValue, let apiVersion = json["apiVersion"]?.stringValue,
              let spec = json["spec"]
        else {
            throw SigstoreError("entry body is missing kind, apiVersion or spec")
        }
        self.kind = kind
        self.apiVersion = apiVersion
        switch (kind, apiVersion) {
        case ("dsse", "0.0.1"):
            guard let signatures = spec["signatures"]?.arrayValue, let first = signatures.first,
                  let signatureText = first["signature"]?.stringValue,
                  let verifierText = first["verifier"]?.stringValue,
                  let verifier = Base64.decodeStandard(verifierText),
                  let hashValue = spec["payloadHash"]?["value"]?.stringValue,
                  spec["payloadHash"]?["algorithm"]?.stringValue == "sha256"
            else {
                throw SigstoreError("invalid dsse v0.0.1 entry")
            }
            signature = Base64.decodeStandard(signatureText) ?? Data()
            verifierPEM = String(decoding: verifier, as: UTF8.self)
            payloadHash = Data(hex: hashValue)
            artifactDigest = nil
        case ("intoto", "0.0.2"):
            guard let content = spec["content"],
                  let signatures = content["envelope"]?["signatures"]?.arrayValue, let first = signatures.first,
                  let sigText = first["sig"]?.stringValue,
                  let publicKeyText = first["publicKey"]?.stringValue,
                  let publicKey = Base64.decodeStandard(publicKeyText),
                  let hashValue = content["payloadHash"]?["value"]?.stringValue
            else {
                throw SigstoreError("invalid intoto v0.0.2 entry")
            }
            // `sig` is base64 of the base64 signature text.
            let innerSignature = Base64.decodeStandard(sigText).map { String(decoding: $0, as: UTF8.self) }
            signature = innerSignature.flatMap(Base64.decodeStandard) ?? Data()
            verifierPEM = String(decoding: publicKey, as: UTF8.self)
            payloadHash = Data(hex: hashValue)
            artifactDigest = nil
        case ("hashedrekord", "0.0.1"):
            guard let signatureText = spec["signature"]?["content"]?.stringValue,
                  let signatureBytes = Base64.decodeStandard(signatureText),
                  let keyText = spec["signature"]?["publicKey"]?["content"]?.stringValue,
                  let key = Base64.decodeStandard(keyText),
                  let algorithm = spec["data"]?["hash"]?["algorithm"]?.stringValue,
                  let value = spec["data"]?["hash"]?["value"]?.stringValue
            else {
                throw SigstoreError("invalid hashedrekord v0.0.1 entry")
            }
            signature = signatureBytes
            verifierPEM = String(decoding: key, as: UTF8.self)
            payloadHash = nil
            artifactDigest = Data(hex: value).map { (algorithm, $0) }
        default:
            throw SigstoreError("unsupported entry type: \(kind) \(apiVersion)")
        }
    }
}
