import Foundation
import SwiftASN1
import X509

/// An RFC 3161 timestamp authority in a trusted root — sigstore-go's
/// `root.SigstoreTimestampingAuthority`.
public struct TimestampingAuthority: Sendable {
    public let root: ParsedCertificate?
    public let intermediates: [ParsedCertificate]
    /// The TSA's signing certificate, when the chain starts with a non-CA.
    public let leaf: ParsedCertificate?
    public let validityPeriodStart: Date?
    public let validityPeriodEnd: Date?
    public let uri: String

    /// `root.ParseTimestampingAuthority`: a non-CA first certificate is
    /// the leaf, the last one the root, those between intermediates.
    init(json: JSONValue) throws {
        var reader = try ProtoJSONReader(json, message: "dev.sigstore.trustroot.v1.CertificateAuthority")
        _ = try reader.message("subject", "subject")
        uri = try reader.string("uri", "uri") ?? ""
        let chain = try reader.message("certChain", "cert_chain")
        let validFor = try reader.message("validFor", "valid_for")
        _ = try reader.string("operator", "operator")
        try reader.finish()
        let certificates = try CertificateAuthority.certificates(in: chain, uri: uri)
        var leaf: ParsedCertificate?, root: ParsedCertificate?
        var intermediates: [ParsedCertificate] = []
        for (index, certificate) in certificates.enumerated() {
            if index == 0, !certificate.isCA {
                leaf = certificate
            } else if index < certificates.count - 1 {
                intermediates.append(certificate)
            } else {
                root = certificate
            }
        }
        self.leaf = leaf
        self.root = root
        self.intermediates = intermediates
        let range = try validFor.map(TimeRange.init(json:))
        validityPeriodStart = range?.start
        validityPeriodEnd = range?.end
    }

    /// `SigstoreTimestampingAuthority.Verify` (timestamp-authority's
    /// `VerifyTimestampResponse`): the response must be signed by this
    /// authority's chain for timestamping, at a time inside its validity
    /// window, over a hash of `signature`. Returns the timestamp.
    func verify(_ signedTimestamp: Data, signature: Data) async throws -> Date {
        guard let root else {
            throw SigstoreError("timestamping authority \(uri.isEmpty ? "" : uri + " ")root certificate is nil")
        }
        var timestamp: RFC3161Timestamp
        do {
            timestamp = try RFC3161Timestamp(response: signedTimestamp)
        } catch {
            throw SigstoreError("error parsing response into Timestamp", error)
        }
        switch timestamp.hashAlgorithm {
        case RFC3161Timestamp.sha1: throw SigstoreError("weak hash algorithm: must be SHA-256, SHA-384, or SHA-512")
        case RFC3161Timestamp.sha256, RFC3161Timestamp.sha384, RFC3161Timestamp.sha512: break
        default: throw SigstoreError("unsupported hash algorithm: must be SHA-256, SHA-384, or SHA-512")
        }

        // verifyTSRWithChain
        if timestamp.certificates.isEmpty, leaf == nil {
            throw SigstoreError("leaf certificate must be present in the TSR or as a verify option")
        }
        let tokenCertificates = timestamp.certificates
        if timestamp.certificates.isEmpty, let leaf {
            timestamp.certificates = [leaf]
        }
        do {
            try timestamp.verifySignature()
        } catch {
            throw SigstoreError("error while verifying signature", error)
        }
        guard let signer = timestamp.signerCertificate else {
            throw SigstoreError("signer certificate was not found")
        }
        if let leaf, leaf.der != signer.der {
            throw SigstoreError("certificate embedded in the TSR does not match the provided TSA certificate")
        }
        let chain: [ParsedCertificate]
        do {
            chain = try await CertificateAuthority.buildChain(
                leaf: signer, intermediates: intermediates + tokenCertificates, roots: [root],
                usage: .ExtendedKeyUsage.timeStamping, at: timestamp.genTime)
        } catch {
            throw SigstoreError("error while verifying signer certificate chain", error)
        }

        try Self.verifyLeafCertificate(signer, chain: chain, expectedLeaf: leaf)

        guard let digest = RFC3161Timestamp.digest(signature, algorithm: timestamp.hashAlgorithm),
              digest == timestamp.hashedMessage
        else {
            throw SigstoreError("hashed messages don't match")
        }
        if let start = validityPeriodStart, timestamp.genTime < start {
            throw SigstoreError("timestamp is before the validity period start")
        }
        if let end = validityPeriodEnd, timestamp.genTime > end {
            throw SigstoreError("timestamp is after the validity period end")
        }
        return timestamp.genTime
    }

    /// `verifyLeafCert`: an end-entity certificate whose extended key
    /// usage is critical and is exactly `timeStamping`, issued like the
    /// trusted leaf, with intermediates that allow timestamping.
    private static func verifyLeafCertificate(
        _ signer: ParsedCertificate, chain: [ParsedCertificate], expectedLeaf: ParsedCertificate?
    ) throws {
        let failure = "failed to verify TSA certificate"
        if signer.isCA {
            throw SigstoreError("\(failure): TSA certificate must be an end-entity certificate, not a CA")
        }
        let ekuExtension = signer.certificate.extensions.first { $0.oid == .X509ExtensionID.extendedKeyUsage }
        guard ekuExtension?.critical == true else {
            throw SigstoreError("\(failure): certificate must set EKU to critical")
        }
        if let expectedLeaf {
            guard expectedLeaf.certificate.issuer == signer.certificate.issuer else {
                throw SigstoreError("\(failure): TSR cert issuer does not match provided TSA cert issuer")
            }
            guard expectedLeaf.certificate.serialNumber == signer.certificate.serialNumber else {
                throw SigstoreError("\(failure): TSR cert serial number does not match provided TSA cert serial number")
            }
        }
        let usages = signer.extendedKeyUsages ?? []
        guard usages.count == 1 else {
            throw SigstoreError("failed to verify EKU on leaf certificate: certificate has \(usages.count) extended "
                + "key usages, expected only one")
        }
        guard usages[0] == .ExtendedKeyUsage.timeStamping else {
            throw SigstoreError("failed to verify EKU on leaf certificate: leaf certificate EKU is not set to "
                + "TimeStamping as required")
        }
        for intermediate in chain.dropFirst().dropLast() {
            guard let intermediateUsages = intermediate.extendedKeyUsages, !intermediateUsages.isEmpty else { continue }
            if !intermediateUsages.contains(.ExtendedKeyUsage.timeStamping),
               !intermediateUsages.contains(.ExtendedKeyUsage.any) {
                throw SigstoreError("failed to verify EKU on leaf certificate: no verified certificate chain met EKU "
                    + "requirements: intermediate certificate does not allow Timestamping usage")
            }
        }
    }
}
