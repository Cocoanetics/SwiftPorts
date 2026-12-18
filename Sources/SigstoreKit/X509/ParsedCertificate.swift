import Foundation
import SwiftASN1
import X509

/// An X.509 certificate with the DER it was parsed from — Go's
/// `x509.Certificate` with its `Raw` bytes.
public struct ParsedCertificate: Sendable, Hashable {
    public let der: Data
    public let certificate: Certificate

    public init(der: Data) throws {
        self.der = der
        self.certificate = try Certificate(derEncoded: [UInt8](der))
    }

    /// Parses the first `CERTIFICATE` block of a PEM document.
    public init(pem: String) throws {
        let document = try PEMDocument(pemString: pem)
        try self.init(der: Data(document.derBytes))
    }

    /// Whether the certificate's basic constraints mark it as a CA.
    public var isCA: Bool {
        guard let constraints = try? certificate.extensions.basicConstraints else { return false }
        if case .isCertificateAuthority = constraints { return true }
        return false
    }

    /// The issuer's `O` values in order (Go's `Issuer.Organization`).
    public var issuerOrganizations: [String] {
        GoName.organizations(certificate.issuer)
    }

    /// The extended key usage OIDs, nil when the extension is absent.
    var extendedKeyUsages: [ASN1ObjectIdentifier]? {
        guard let usage = try? certificate.extensions.extendedKeyUsage else { return nil }
        return usage.map { ASN1ObjectIdentifier($0) }
    }

    /// The certificate's `SubjectPublicKeyInfo` exactly as encoded in the
    /// TBS certificate (Go's `RawSubjectPublicKeyInfo`).
    var rawSubjectPublicKeyInfo: [UInt8] {
        get throws {
            let tbs = try DER.parse(certificate.tbsCertificateBytes)
            guard case .constructed(let children) = tbs.content else {
                throw SigstoreError("malformed TBS certificate")
            }
            var nodes = Array(children)
            if let first = nodes.first,
               first.identifier == ASN1Identifier(tagWithNumber: 0, tagClass: .contextSpecific) {
                nodes.removeFirst()
            }
            // serialNumber, signature, issuer, validity, subject, spki
            guard nodes.count > 5 else { throw SigstoreError("malformed TBS certificate") }
            return Array(nodes[5].encodedBytes)
        }
    }
}
