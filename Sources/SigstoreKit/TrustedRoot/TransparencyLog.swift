import Foundation
import X509

/// A Rekor or Certificate Transparency log in a trusted root —
/// sigstore-go's `root.TransparencyLog`.
public struct TransparencyLog: Sendable {
    public let baseURL: String
    public let id: Data
    public let validityPeriodStart: Date?
    public let validityPeriodEnd: Date?
    /// The key's DER `SubjectPublicKeyInfo`.
    public let publicKeyDER: Data
    public let publicKey: Certificate.PublicKey
    /// The `PublicKeyDetails` name, such as `PKIX_ECDSA_P256_SHA_256`.
    public let keyDetails: String

    private static let supportedKeys: Set<String> = [
        "PKIX_ECDSA_P256_SHA_256", "PKIX_ECDSA_P384_SHA_384", "PKIX_ECDSA_P521_SHA_512",
        "PKIX_RSA_PKCS1V15_2048_SHA256", "PKIX_RSA_PKCS1V15_3072_SHA256", "PKIX_RSA_PKCS1V15_4096_SHA256",
        "PKIX_ED25519"
    ]

    /// `root.ParseTransparencyLogs` for one `TransparencyLogInstance`.
    init(json: JSONValue) throws {
        var reader = try ProtoJSONReader(json, message: "dev.sigstore.trustroot.v1.TransparencyLogInstance")
        baseURL = try reader.string("baseUrl", "base_url") ?? ""
        let hashAlgorithm = try reader.value("hashAlgorithm", "hash_algorithm")
        let publicKey = try reader.message("publicKey", "public_key")
        let logID = try reader.message("logId", "log_id")
        _ = try reader.message("checkpointKeyId", "checkpoint_key_id")
        _ = try reader.string("operator", "operator")
        try reader.finish()

        let algorithm: String
        switch hashAlgorithm {
        case .string(let name)?: algorithm = name
        case .number(let number)?: algorithm = number == "1" ? "SHA2_256" : number
        default: algorithm = "HASH_ALGORITHM_UNSPECIFIED"
        }
        guard algorithm == "SHA2_256" else {
            throw SigstoreError("unsupported tlog hash algorithm: \(algorithm)")
        }
        guard let logID else { throw SigstoreError("tlog missing log ID") }
        var idReader = try ProtoJSONReader(logID, message: "dev.sigstore.common.v1.LogId")
        guard let keyID = try idReader.bytes("keyId", "key_id") else {
            throw SigstoreError("tlog missing log ID key ID")
        }
        try idReader.finish()
        id = keyID

        guard let publicKey else { throw SigstoreError("tlog missing public key") }
        var keyReader = try ProtoJSONReader(publicKey, message: "dev.sigstore.common.v1.PublicKey")
        let rawBytes = try keyReader.bytes("rawBytes", "raw_bytes")
        let details: String
        switch try keyReader.value("keyDetails", "key_details") {
        case .string(let name)?: details = name
        default: details = "PUBLIC_KEY_DETAILS_UNSPECIFIED"
        }
        let validFor = try keyReader.message("validFor", "valid_for")
        try keyReader.finish()
        guard let rawBytes else { throw SigstoreError("tlog missing public key raw bytes") }
        guard Self.supportedKeys.contains(details) else {
            throw SigstoreError("unsupported tlog public key type: \(details)")
        }
        do {
            self.publicKey = try Certificate.PublicKey(derEncoded: [UInt8](rawBytes))
        } catch {
            throw SigstoreError("failed to parse public key for tlog: \(baseURL)", error)
        }
        publicKeyDER = rawBytes
        keyDetails = details

        guard let validFor else { throw SigstoreError("tlog missing public key validity period") }
        let range = try TimeRange(json: validFor)
        guard let start = range.start else {
            throw SigstoreError("tlog missing public key validity period start time")
        }
        validityPeriodStart = start
        validityPeriodEnd = range.end
    }
}
