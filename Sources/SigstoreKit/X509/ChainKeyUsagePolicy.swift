import Foundation
import SwiftASN1
import X509

/// The parts of Go's `x509.Certificate.Verify` that swift-certificates'
/// `RFC5280Policy` leaves out, for chains built with `KeyUsages` set:
///
/// - the requested extended key usage must survive every certificate in
///   the chain (`checkChainForKeyUsage`): a certificate without the
///   extension, or with `anyExtendedKeyUsage`, allows everything;
/// - critical extensions Go understands (SAN, EKU, key identifiers,
///   policies, CRL distribution points, authority info access) don't make
///   a chain unverifiable.
struct ChainKeyUsagePolicy: VerifierPolicy {
    let usage: ASN1ObjectIdentifier

    let verifyingCriticalExtensions: [ASN1ObjectIdentifier] = [
        .X509ExtensionID.subjectAlternativeName,
        .X509ExtensionID.extendedKeyUsage,
        .X509ExtensionID.authorityKeyIdentifier,
        .X509ExtensionID.subjectKeyIdentifier,
        .X509ExtensionID.authorityInformationAccess,
        [2, 5, 29, 31],  // CRL distribution points
        [2, 5, 29, 32]  // certificate policies
    ]

    init(usage: ASN1ObjectIdentifier) {
        self.usage = usage
    }

    mutating func chainMeetsPolicyRequirements(chain: UnverifiedCertificateChain) async -> PolicyEvaluationResult {
        for certificate in chain.reversed() {
            guard let usages = try? certificate.extensions.extendedKeyUsage else { continue }
            let oids = usages.map { ASN1ObjectIdentifier($0) }
            if oids.isEmpty || oids.contains(ASN1ObjectIdentifier.ExtendedKeyUsage.any) { continue }
            if !oids.contains(usage) {
                return .failsToMeetPolicy(reason: "x509: certificate specifies an incompatible key usage")
            }
        }
        return .meetsPolicy
    }
}
