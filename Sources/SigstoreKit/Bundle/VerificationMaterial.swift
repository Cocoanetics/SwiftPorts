import Foundation

/// `dev.sigstore.bundle.v1.VerificationMaterial`: the signing key or
/// certificate, the transparency-log entries and the RFC 3161
/// timestamps.
public struct VerificationMaterial: Sendable, Equatable {
    public enum Content: Sendable, Equatable {
        /// A key hint, for bundles signed with a long-lived key.
        case publicKey(hint: String)
        /// DER certificates, leaf first (v0.1 / v0.2 bundles).
        case x509CertificateChain([Data])
        /// The DER leaf certificate (v0.3 bundles).
        case certificate(Data)
    }

    public var content: Content?
    public var tlogEntries: [TransparencyLogEntry]
    /// nil when the field is absent; present-but-empty prints as `{}`.
    public var timestampVerificationData: TimestampVerificationData?

    public init(
        content: Content?, tlogEntries: [TransparencyLogEntry], timestampVerificationData: TimestampVerificationData?
    ) {
        self.content = content
        self.tlogEntries = tlogEntries
        self.timestampVerificationData = timestampVerificationData
    }

    init(json: JSONValue) throws {
        var reader = try ProtoJSONReader(json, message: "dev.sigstore.bundle.v1.VerificationMaterial")
        let publicKey = try reader.message("publicKey", "public_key")
        let chain = try reader.message("x509CertificateChain", "x509_certificate_chain")
        let certificate = try reader.message("certificate", "certificate")
        guard [publicKey, chain, certificate].compactMap({ $0 }).count <= 1 else {
            throw SigstoreError("proto: oneof dev.sigstore.bundle.v1.VerificationMaterial.content is already set")
        }
        if let publicKey {
            var key = try ProtoJSONReader(publicKey, message: "dev.sigstore.common.v1.PublicKeyIdentifier")
            content = .publicKey(hint: try key.string("hint", "hint") ?? "")
            try key.finish()
        } else if let chain {
            var chainReader = try ProtoJSONReader(chain, message: "dev.sigstore.common.v1.X509CertificateChain")
            let certificates = try chainReader.array("certificates", "certificates").map(Self.certificateBytes)
            content = .x509CertificateChain(certificates)
            try chainReader.finish()
        } else if let certificate {
            content = .certificate(try Self.certificateBytes(certificate))
        } else {
            content = nil
        }
        tlogEntries = try reader.array("tlogEntries", "tlog_entries").map(TransparencyLogEntry.init(json:))
        timestampVerificationData = try reader.message("timestampVerificationData", "timestamp_verification_data")
            .map(TimestampVerificationData.init(json:))
        try reader.finish()
    }

    private static func certificateBytes(_ json: JSONValue) throws -> Data {
        var reader = try ProtoJSONReader(json, message: "dev.sigstore.common.v1.X509Certificate")
        let bytes = try reader.bytes("rawBytes", "raw_bytes") ?? Data()
        try reader.finish()
        return bytes
    }

    /// The leaf certificate's DER bytes, if the material has one.
    public var leafCertificateBytes: Data? {
        switch content {
        case .certificate(let der): return der
        case .x509CertificateChain(let chain): return chain.first
        default: return nil
        }
    }

    func protoJSON() -> String {
        var fields: [String] = []
        switch content {
        case .publicKey(let hint):
            fields.append("\"publicKey\":" + (hint.isEmpty ? "{}" : "{\"hint\":\(JSONText.protoString(hint))}"))
        case .x509CertificateChain(let chain):
            let certificates = chain.map(Self.certificateJSON).joined(separator: ",")
            fields.append("\"x509CertificateChain\":" + (chain.isEmpty ? "{}" : "{\"certificates\":[\(certificates)]}"))
        case .certificate(let der):
            fields.append("\"certificate\":" + Self.certificateJSON(der))
        case nil:
            break
        }
        if !tlogEntries.isEmpty {
            fields.append("\"tlogEntries\":[" + tlogEntries.map { $0.protoJSON() }.joined(separator: ",") + "]")
        }
        if let timestampVerificationData {
            fields.append("\"timestampVerificationData\":" + timestampVerificationData.protoJSON())
        }
        return "{" + fields.joined(separator: ",") + "}"
    }

    private static func certificateJSON(_ der: Data) -> String {
        der.isEmpty ? "{}" : "{\"rawBytes\":\"\(der.base64EncodedString())\"}"
    }
}
