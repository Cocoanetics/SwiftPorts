import Foundation
import SwiftASN1
import X509

/// sigstore-go's `certificate.Summary`: the signing certificate's issuer,
/// its Subject Alternative Name and its Fulcio extensions — what identity
/// policy checks and what `--format json` prints as
/// `verificationResult.signature.certificate`.
public struct CertificateSummary: Sendable, Equatable {
    /// The issuing CA's name, as Go's `pkix.Name.String()` prints it.
    public var certificateIssuer: String
    public var subjectAlternativeName: String
    public var extensions: FulcioExtensions

    public init(certificateIssuer: String, subjectAlternativeName: String, extensions: FulcioExtensions) {
        self.certificateIssuer = certificateIssuer
        self.subjectAlternativeName = subjectAlternativeName
        self.extensions = extensions
    }

    /// `certificate.SummarizeCertificate`: the first URI SAN, else the
    /// first email SAN, else a Fulcio `OtherName` username.
    public init(certificate: Certificate) throws {
        let extensions = try FulcioExtensions(certificate: certificate)
        var san = ""
        if let names = try? certificate.extensions.subjectAlternativeNames {
            var uri: String?, email: String?, otherName: String?
            for name in names {
                switch name {
                case .uniformResourceIdentifier(let value): uri = uri ?? value
                case .rfc822Name(let value): email = email ?? value
                case .otherName(let other) where other.typeID == [1, 3, 6, 1, 4, 1, 57264, 1, 7]:
                    otherName = otherName ?? other.value.flatMap(Self.otherNameText)
                default: break
                }
            }
            san = uri ?? email ?? otherName ?? ""
        }
        guard !san.isEmpty else {
            throw SigstoreError("no Subject Alternative Name found")
        }
        self.init(
            certificateIssuer: GoName.string(certificate.issuer),
            subjectAlternativeName: san,
            extensions: extensions)
    }

    /// The UTF8String value of a Fulcio username OtherName.
    private static func otherNameText(_ value: ASN1Any) -> String? {
        guard let string = try? ASN1UTF8String(asn1Any: value) else { return nil }
        return String(decoding: string.bytes, as: UTF8.self)
    }

    /// The summary as `encoding/json` writes it: `certificateIssuer` and
    /// `subjectAlternativeName` always, then the non-empty extensions.
    func json(escapeHTML: Bool) -> String {
        let members = [
            "\"certificateIssuer\":" + JSONText.goString(certificateIssuer, escapeHTML: escapeHTML),
            "\"subjectAlternativeName\":" + JSONText.goString(subjectAlternativeName, escapeHTML: escapeHTML)
        ] + extensions.jsonMembers(escapeHTML: escapeHTML)
        return "{" + members.joined(separator: ",") + "}"
    }
}
