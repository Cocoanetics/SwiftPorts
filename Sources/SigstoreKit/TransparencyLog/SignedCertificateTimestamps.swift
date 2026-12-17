import Crypto
import Foundation
import SwiftASN1
import X509

/// Embedded Certificate Transparency SCTs (RFC 6962 §3.3) — sigstore-go's
/// `verify.VerifySignedCertificateTimestamp` on certificate-transparency-go.
enum SignedCertificateTimestamps {
    static let extensionOID: ASN1ObjectIdentifier = [1, 3, 6, 1, 4, 1, 11129, 2, 4, 2]

    struct Timestamp {
        let version: UInt8
        let logID: Data
        let timestamp: UInt64
        let extensions: Data
        let hashAlgorithm: UInt8
        let signatureAlgorithm: UInt8
        let signature: Data
    }

    /// At least `threshold` distinct trusted CT logs must have signed the
    /// leaf's precertificate, at a time inside their key's validity window.
    static func verify(chain: [ParsedCertificate], threshold: Int, trustedRoot: TrustedRoot) throws {
        guard let leaf = chain.first else { throw SigstoreError("no chains provided") }
        let timestamps = try parse(leaf)
        var verified: Set<Data> = []
        for sct in timestamps where !verified.contains(sct.logID) {
            guard let log = trustedRoot.ctLogs[sct.logID.hexString] else { continue }
            let time = Date(timeIntervalSince1970: TimeInterval(sct.timestamp) / 1000)
            if let start = log.validityPeriodStart, time < start { continue }
            if let end = log.validityPeriodEnd, time > end { continue }
            guard chain.count >= 2 else { continue }
            if (try? verify(sct, leaf: leaf, issuer: chain[1], log: log)) == true {
                verified.insert(sct.logID)
            }
        }
        guard verified.count >= threshold else {
            throw SigstoreError("only able to verify \(verified.count) SCT entries; unable to meet threshold of "
                + "\(threshold)")
        }
    }

    /// The SCT list in the leaf's `1.3.6.1.4.1.11129.2.4.2` extension.
    static func parse(_ certificate: ParsedCertificate) throws -> [Timestamp] {
        guard let ext = certificate.certificate.extensions.first(where: { $0.oid == extensionOID }) else { return [] }
        let list = try ASN1OctetString(derEncoded: ext.value)
        var reader = TLSReader(Array(list.bytes))
        var entries = try reader.vector(lengthBytes: 2)
        guard reader.isAtEnd else { throw SigstoreError("trailing data after SCT list") }
        var timestamps: [Timestamp] = []
        while !entries.isAtEnd {
            var sct = try entries.vector(lengthBytes: 2)
            let version = try sct.byte()
            let logID = try sct.bytes(32)
            let timestamp = try sct.integer(8)
            let extensions = try sct.vector(lengthBytes: 2).remaining
            let hash = try sct.byte()
            let signatureAlgorithm = try sct.byte()
            let signature = try sct.vector(lengthBytes: 2).remaining
            guard sct.isAtEnd else { throw SigstoreError("trailing data in SCT") }
            timestamps.append(Timestamp(
                version: version, logID: Data(logID), timestamp: timestamp, extensions: Data(extensions),
                hashAlgorithm: hash, signatureAlgorithm: signatureAlgorithm, signature: Data(signature)))
        }
        return timestamps
    }

    /// `ctutil.VerifySCT` for an embedded SCT: the log's signature over the
    /// precertificate entry built from the leaf and its issuer.
    static func verify(
        _ sct: Timestamp, leaf: ParsedCertificate, issuer: ParsedCertificate, log: TransparencyLog
    ) throws -> Bool {
        guard sct.version == 0, sct.hashAlgorithm == 4 else { return false }  // v1, SHA-256
        let tbs = try precertificateTBS(leaf)
        guard tbs.count < 1 << 24, sct.extensions.count < 1 << 16 else { return false }
        var input = Data([sct.version, 0])  // signature_type = certificate_timestamp
        input.append(contentsOf: withUnsafeBytes(of: sct.timestamp.bigEndian, Array.init))
        input.append(contentsOf: [0, 1])  // entry_type = precert_entry
        input.append(Data(SHA256.hash(data: try issuer.rawSubjectPublicKeyInfo)))
        input.append(contentsOf: [UInt8(tbs.count >> 16 & 0xFF), UInt8(tbs.count >> 8 & 0xFF), UInt8(tbs.count & 0xFF)])
        input.append(contentsOf: tbs)
        input.append(contentsOf: [UInt8(sct.extensions.count >> 8 & 0xFF), UInt8(sct.extensions.count & 0xFF)])
        input.append(sct.extensions)
        return TransparencyLogVerifier.verify(sct.signature, over: input, with: log.publicKey)
    }

    /// The leaf's TBS certificate without its SCT list extension
    /// (`x509.BuildPrecertTBS`).
    static func precertificateTBS(_ leaf: ParsedCertificate) throws -> [UInt8] {
        let tbs = try DER.parse(leaf.certificate.tbsCertificateBytes)
        guard case .constructed(let children) = tbs.content else { throw SigstoreError("malformed TBS certificate") }
        let extensionsTag = ASN1Identifier(tagWithNumber: 3, tagClass: .contextSpecific)
        var serializer = DER.Serializer()
        try serializer.appendConstructedNode(identifier: .sequence) { coder in
            for child in children {
                guard child.identifier == extensionsTag else {
                    coder.serialize(child)
                    continue
                }
                guard case .constructed(let wrapped) = child.content, let list = wrapped.first(where: { _ in true }),
                      case .constructed(let extensions) = list.content
                else { throw SigstoreError("malformed certificate extensions") }
                let kept = try extensions.filter { ext in
                    guard case .constructed(let parts) = ext.content, let oid = parts.first(where: { _ in true }) else {
                        return true
                    }
                    return try ASN1ObjectIdentifier(derEncoded: oid) != extensionOID
                }
                guard !kept.isEmpty else { continue }
                coder.appendConstructedNode(identifier: extensionsTag) { tagged in
                    tagged.appendConstructedNode(identifier: .sequence) { sequence in
                        for ext in kept { sequence.serialize(ext) }
                    }
                }
            }
        }
        return serializer.serializedBytes
    }
}
