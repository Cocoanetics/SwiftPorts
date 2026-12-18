import Foundation
import X509

/// A Sigstore trusted root (`dev.sigstore.trustroot.v1.TrustedRoot`) —
/// sigstore-go's `root.TrustedRoot`: the Fulcio certificate authorities,
/// Rekor and CT log keys, and timestamp authorities a verifier trusts.
public struct TrustedRoot: Sendable {
    public static let mediaType01 = "application/vnd.dev.sigstore.trustedroot+json;version=0.1"

    public let mediaType: String
    /// Rekor logs keyed by the hex of their log ID.
    public let rekorLogs: [String: TransparencyLog]
    public let certificateAuthorities: [CertificateAuthority]
    /// Certificate Transparency logs keyed by the hex of their log ID.
    public let ctLogs: [String: TransparencyLog]
    public let timestampingAuthorities: [TimestampingAuthority]

    /// `root.NewTrustedRootFromJSON`.
    public init(json data: Data) throws {
        let value: JSONValue
        do {
            value = try JSONValue.parse(data)
        } catch {
            throw SigstoreError("failed to proto-json unmarshal trusted root", error)
        }
        var reader: ProtoJSONReader
        let tlogs: [JSONValue], cas: [JSONValue], ctlogs: [JSONValue], tsas: [JSONValue]
        do {
            reader = try ProtoJSONReader(value, message: "dev.sigstore.trustroot.v1.TrustedRoot")
            mediaType = try reader.string("mediaType", "media_type") ?? ""
            tlogs = try reader.array("tlogs", "tlogs")
            cas = try reader.array("certificateAuthorities", "certificate_authorities")
            ctlogs = try reader.array("ctlogs", "ctlogs")
            tsas = try reader.array("timestampAuthorities", "timestamp_authorities")
            try reader.finish()
        } catch {
            throw SigstoreError("failed to proto-json unmarshal trusted root", error)
        }
        guard mediaType == Self.mediaType01 else {
            throw SigstoreError("unsupported TrustedRoot media type: \(mediaType)")
        }
        rekorLogs = try Self.transparencyLogs(tlogs)
        certificateAuthorities = try cas.map { try CertificateAuthority(json: $0) }
        timestampingAuthorities = try tsas.map { try TimestampingAuthority(json: $0) }
        ctLogs = try Self.transparencyLogs(ctlogs)
    }

    private static func transparencyLogs(_ values: [JSONValue]) throws -> [String: TransparencyLog] {
        var logs: [String: TransparencyLog] = [:]
        for value in values {
            let log = try TransparencyLog(json: value)
            logs[log.id.hexString] = log
        }
        return logs
    }
}
