import Foundation
@_spi(FixedExpiryValidationTime) import X509
import SwiftASN1

/// A Fulcio certificate authority in a trusted root —
/// sigstore-go's `root.FulcioCertificateAuthority`.
public struct CertificateAuthority: Sendable {
    public let root: ParsedCertificate
    /// Intermediates, issuing certificate first.
    public let intermediates: [ParsedCertificate]
    public let validityPeriodStart: Date?
    public let validityPeriodEnd: Date?
    public let uri: String

    /// `root.ParseCertificateAuthority`: the last certificate of the chain
    /// is the root, the ones before it are intermediates.
    init(json: JSONValue) throws {
        var reader = try ProtoJSONReader(json, message: "dev.sigstore.trustroot.v1.CertificateAuthority")
        _ = try reader.message("subject", "subject")
        uri = try reader.string("uri", "uri") ?? ""
        let chain = try reader.message("certChain", "cert_chain")
        let validFor = try reader.message("validFor", "valid_for")
        _ = try reader.string("operator", "operator")
        try reader.finish()
        let certificates = try Self.certificates(in: chain, uri: uri)
        root = certificates[certificates.count - 1]
        intermediates = Array(certificates.dropLast())
        let range = try validFor.map(TimeRange.init(json:))
        validityPeriodStart = range?.start
        validityPeriodEnd = range?.end
    }

    static func certificates(in chain: JSONValue?, uri: String) throws -> [ParsedCertificate] {
        guard let chain else { throw SigstoreError("CertificateAuthority missing cert chain") }
        var reader = try ProtoJSONReader(chain, message: "dev.sigstore.common.v1.X509CertificateChain")
        let elements = try reader.array("certificates", "certificates")
        try reader.finish()
        guard !elements.isEmpty else { throw SigstoreError("CertificateAuthority cert chain is empty") }
        return try elements.map { element in
            var certificate = try ProtoJSONReader(element, message: "dev.sigstore.common.v1.X509Certificate")
            let der = try certificate.bytes("rawBytes", "raw_bytes") ?? Data()
            try certificate.finish()
            do {
                return try ParsedCertificate(der: der)
            } catch {
                throw SigstoreError("failed to parse certificate for \(uri)", error)
            }
        }
    }

    /// `FulcioCertificateAuthority.Verify`: inside the authority's
    /// validity window, build a code-signing chain from `leaf` to this
    /// root that is valid at `observerTimestamp`. Returns the chain, leaf
    /// first.
    func verify(_ leaf: ParsedCertificate, at observerTimestamp: Date) async throws -> [ParsedCertificate] {
        if let start = validityPeriodStart, observerTimestamp < start {
            throw SigstoreError("certificate is not valid yet")
        }
        if let end = validityPeriodEnd, observerTimestamp > end {
            throw SigstoreError("certificate is no longer valid")
        }
        return try await Self.buildChain(
            leaf: leaf, intermediates: intermediates, roots: [root],
            usage: .ExtendedKeyUsage.codeSigning, at: observerTimestamp)
    }

    /// Path validation the way Go's `x509.Certificate.Verify` runs it with
    /// `CurrentTime` and `KeyUsages` set.
    static func buildChain(
        leaf: ParsedCertificate,
        intermediates: [ParsedCertificate],
        roots: [ParsedCertificate],
        usage: ASN1ObjectIdentifier,
        at time: Date
    ) async throws -> [ParsedCertificate] {
        var verifier = Verifier(rootCertificates: CertificateStore(roots.map(\.certificate))) {
            RFC5280Policy(fixedExpiryValidationTime: time)
            ChainKeyUsagePolicy(usage: usage)
        }
        let result = await verifier.validate(
            leaf: leaf.certificate, intermediates: CertificateStore(intermediates.map(\.certificate)))
        switch result {
        case .validCertificate(let chain):
            let known = [leaf] + intermediates + roots
            return chain.map { certificate in
                known.first { $0.certificate == certificate } ?? leaf
            }
        case .couldNotValidate(let failures):
            let reasons = failures.map { String(describing: $0.policyFailureReason) }
            throw SigstoreError("x509: certificate chain verification failed: \(reasons.joined(separator: "; "))")
        }
    }
}
