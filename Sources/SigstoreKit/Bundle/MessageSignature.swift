import Foundation

/// `dev.sigstore.common.v1.MessageSignature`: a signature over an artifact
/// digest. gh verifies DSSE attestations only; this is parsed so such
/// bundles load and re-serialize like upstream.
public struct MessageSignature: Sendable, Equatable {
    /// `HashAlgorithm` enum name (`SHA2_256` …); empty when unspecified.
    public var digestAlgorithm: String
    public var digest: Data
    /// Whether `messageDigest` was present.
    public var hasMessageDigest: Bool
    public var signature: Data

    private static let hashAlgorithms = [
        "HASH_ALGORITHM_UNSPECIFIED", "SHA2_256", "SHA2_384", "SHA2_512", "SHA3_256", "SHA3_384"
    ]

    init(json: JSONValue) throws {
        var reader = try ProtoJSONReader(json, message: "dev.sigstore.common.v1.MessageSignature")
        if let messageDigest = try reader.message("messageDigest", "message_digest") {
            var digestReader = try ProtoJSONReader(messageDigest, message: "dev.sigstore.common.v1.HashOutput")
            switch try digestReader.value("algorithm", "algorithm") {
            case .string(let name)? where Self.hashAlgorithms.contains(name):
                digestAlgorithm = name == Self.hashAlgorithms[0] ? "" : name
            case .number(let number)? where Int(number).map(Self.hashAlgorithms.indices.contains) == true:
                digestAlgorithm = Int(number) == 0 ? "" : Self.hashAlgorithms[Int(number)!]
            case nil:
                digestAlgorithm = ""
            case let other?:
                throw SigstoreError("proto: invalid value for enum field algorithm: \(other.compactText())")
            }
            digest = try digestReader.bytes("digest", "digest") ?? Data()
            try digestReader.finish()
            hasMessageDigest = true
        } else {
            digestAlgorithm = ""
            digest = Data()
            hasMessageDigest = false
        }
        signature = try reader.bytes("signature", "signature") ?? Data()
        try reader.finish()
    }

    func protoJSON() -> String {
        var fields: [String] = []
        if hasMessageDigest {
            var members: [String] = []
            if !digestAlgorithm.isEmpty { members.append("\"algorithm\":\(JSONText.protoString(digestAlgorithm))") }
            if !digest.isEmpty { members.append("\"digest\":\"\(digest.base64EncodedString())\"") }
            fields.append("\"messageDigest\":{" + members.joined(separator: ",") + "}")
        }
        if !signature.isEmpty { fields.append("\"signature\":\"\(signature.base64EncodedString())\"") }
        return "{" + fields.joined(separator: ",") + "}"
    }
}
