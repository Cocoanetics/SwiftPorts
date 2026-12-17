import Foundation

/// sigstore-go's `verify.VerificationResult`: what a successful
/// verification established. Only the certificate summary and the
/// verified timestamps are beyond the signer's control; the statement's
/// predicate is whatever the signing workflow wrote.
public struct VerificationResult: Sendable, Equatable {
    public static let mediaType01 = "application/vnd.dev.sigstore.verificationresult+json;version=0.1"

    public var mediaType = VerificationResult.mediaType01
    public var statement: InTotoStatement?
    /// The signing certificate's summary.
    public var certificate: CertificateSummary?
    public var verifiedTimestamps: [VerifiedTimestamp]
    public var verifiedIdentity: CertificateIdentity?

    public init(
        statement: InTotoStatement?,
        certificate: CertificateSummary?,
        verifiedTimestamps: [VerifiedTimestamp],
        verifiedIdentity: CertificateIdentity?
    ) {
        self.statement = statement
        self.certificate = certificate
        self.verifiedTimestamps = verifiedTimestamps
        self.verifiedIdentity = verifiedIdentity
    }

    /// The result as upstream's `VerificationResult.MarshalJSON` writes it:
    /// `encoding/json` (HTML escaping on) around the protojson statement,
    /// with `statement` last.
    public func json(localTimeZone: TimeZone = .current) -> String {
        var members = ["\"mediaType\":" + JSONText.goString(mediaType, escapeHTML: true)]
        if let certificate {
            members.append("\"signature\":{\"certificate\":" + certificate.json(escapeHTML: true) + "}")
        }
        let timestamps = verifiedTimestamps.map { $0.json(localTimeZone: localTimeZone, escapeHTML: true) }
        members.append("\"verifiedTimestamps\":[" + timestamps.joined(separator: ",") + "]")
        if let verifiedIdentity {
            members.append("\"verifiedIdentity\":" + verifiedIdentity.json(escapeHTML: true))
        }
        members.append("\"statement\":" + JSONText.htmlEscaped(statement?.protoJSON() ?? "{}"))
        return "{" + members.joined(separator: ",") + "}"
    }
}
