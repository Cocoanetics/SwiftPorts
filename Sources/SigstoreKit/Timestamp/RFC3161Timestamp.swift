import Crypto
import Foundation
import SwiftASN1
import X509

/// An RFC 3161 time-stamp response, parsed the way `digitorus/timestamp`
/// and `digitorus/pkcs7` read it for sigstore-go: the CMS `SignedData`
/// token, its single signer and the `TSTInfo` it signs.
struct RFC3161Timestamp {
    /// The `TimeStampToken` (`ContentInfo`) DER.
    let rawToken: [UInt8]
    /// Certificates embedded in the token.
    var certificates: [ParsedCertificate]
    /// The signer's `IssuerAndSerialNumber`.
    let signerIssuer: ArraySlice<UInt8>
    let signerSerial: ArraySlice<UInt8>
    let digestAlgorithm: ASN1ObjectIdentifier
    let signatureAlgorithm: ASN1ObjectIdentifier
    let signature: [UInt8]
    /// The signed attributes re-tagged as a DER `SET OF`, nil without any.
    let signedAttributes: [UInt8]?
    let messageDigestAttribute: [UInt8]?
    let signingTimeAttribute: Date?
    /// The encapsulated `TSTInfo` DER.
    let content: [UInt8]

    // TSTInfo
    let policy: ASN1ObjectIdentifier
    let hashAlgorithm: ASN1ObjectIdentifier
    let hashedMessage: [UInt8]
    let genTime: Date

    static let sha1: ASN1ObjectIdentifier = [1, 3, 14, 3, 2, 26]
    static let sha256: ASN1ObjectIdentifier = [2, 16, 840, 1, 101, 3, 4, 2, 1]
    static let sha384: ASN1ObjectIdentifier = [2, 16, 840, 1, 101, 3, 4, 2, 2]
    static let sha512: ASN1ObjectIdentifier = [2, 16, 840, 1, 101, 3, 4, 2, 3]
    private static let signedData: ASN1ObjectIdentifier = [1, 2, 840, 113_549, 1, 7, 2]
    private static let messageDigestOID: ASN1ObjectIdentifier = [1, 2, 840, 113_549, 1, 9, 4]
    private static let signingTimeOID: ASN1ObjectIdentifier = [1, 2, 840, 113_549, 1, 9, 5]

    /// `timestamp.ParseResponse` on a DER `TimeStampResp`.
    init(response bytes: Data) throws {
        let node = try Self.node(DER.parse([UInt8](bytes)), "Time-Stamp response")
        guard node.encodedBytes.count == bytes.count else {
            throw SigstoreError("trailing data in Time-Stamp response")
        }
        var children = try Self.children(node)
        let statusInfo = try Self.children(Self.next(&children))
        guard let statusNode = statusInfo.first else { throw SigstoreError("timestamp response is not valid: missing "
            + "status") }
        let status = try Int(derEncoded: statusNode)
        if status > 0 {
            throw SigstoreError("timestamp response is not valid: status \(status)")
        }
        guard let token = children.first else {
            throw SigstoreError("no pkcs7 data in Time-Stamp response")
        }
        try self.init(token: Array(token.encodedBytes))
        if !certificates.isEmpty {
            try verifySignature()
        }
    }

    /// `pkcs7.Parse` + `timestamp.Parse` on a `ContentInfo`.
    init(token: [UInt8]) throws {
        rawToken = token
        let contentInfo = try Self.children(DER.parse(token))
        guard contentInfo.count == 2,
              try ASN1ObjectIdentifier(derEncoded: contentInfo[0]) == Self.signedData,
              contentInfo[1].identifier == ASN1Identifier(tagWithNumber: 0, tagClass: .contextSpecific)
        else { throw SigstoreError("pkcs7: only SignedData is supported") }
        var signedData = try Self.children(Self.children(contentInfo[1]).first ?? contentInfo[1])
        _ = try Self.next(&signedData)  // version
        _ = try Self.next(&signedData)  // digestAlgorithms
        let encapsulated = try Self.children(Self.next(&signedData))
        guard encapsulated.count == 2,
              encapsulated[1].identifier == ASN1Identifier(tagWithNumber: 0, tagClass: .contextSpecific),
              let octets = try Self.children(encapsulated[1]).first
        else { throw SigstoreError("pkcs7: missing encapsulated TSTInfo") }
        content = Array(try ASN1OctetString(derEncoded: octets).bytes)

        var certificates: [ParsedCertificate] = []
        var signerInfos: ASN1Node?
        while let next = signedData.first {
            signedData.removeFirst()
            if next.identifier == ASN1Identifier(tagWithNumber: 0, tagClass: .contextSpecific) {
                certificates = try Self.children(next).map { try ParsedCertificate(der: Data($0.encodedBytes)) }
            } else if next.identifier == .set {
                signerInfos = next
            }
        }
        self.certificates = certificates
        guard let signerInfos, let signer = try Self.children(signerInfos).first,
              try Self.children(signerInfos).count == 1
        else { throw SigstoreError("pkcs7: Message has no signers") }

        var info = try Self.children(signer)
        _ = try Self.next(&info)  // version
        let identifier = try Self.children(Self.next(&info))
        guard identifier.count == 2 else { throw SigstoreError("pkcs7: unsupported signer identifier") }
        signerIssuer = identifier[0].encodedBytes
        signerSerial = identifier[1].encodedBytes
        digestAlgorithm = try Self.algorithm(Self.next(&info))
        var attributes: [UInt8]?
        var messageDigest: [UInt8]?
        var signingTime: Date?
        if let candidate = info.first,
           candidate.identifier == ASN1Identifier(tagWithNumber: 0, tagClass: .contextSpecific) {
            info.removeFirst()
            attributes = [0x31] + candidate.encodedBytes.dropFirst()
            for attribute in try Self.children(candidate) {
                let parts = try Self.children(attribute)
                guard parts.count == 2, let value = try Self.children(parts[1]).first else { continue }
                let type = try ASN1ObjectIdentifier(derEncoded: parts[0])
                if type == Self.messageDigestOID {
                    messageDigest = Array(try ASN1OctetString(derEncoded: value).bytes)
                } else if type == Self.signingTimeOID {
                    signingTime = try? Self.date(UTCTime(derEncoded: value))
                }
            }
        }
        signedAttributes = attributes
        messageDigestAttribute = messageDigest
        signingTimeAttribute = signingTime
        signatureAlgorithm = try Self.algorithm(Self.next(&info))
        signature = Array(try ASN1OctetString(derEncoded: Self.next(&info)).bytes)

        // TSTInfo ::= SEQUENCE { version, policy, messageImprint, serialNumber, genTime, … }
        var tstInfo = try Self.children(DER.parse(content))
        _ = try Self.next(&tstInfo)
        policy = try ASN1ObjectIdentifier(derEncoded: Self.next(&tstInfo))
        let imprint = try Self.children(Self.next(&tstInfo))
        guard imprint.count == 2 else { throw SigstoreError("invalid TSTInfo message imprint") }
        hashAlgorithm = try Self.algorithm(imprint[0])
        hashedMessage = Array(try ASN1OctetString(derEncoded: imprint[1]).bytes)
        guard !hashedMessage.isEmpty else {
            throw SigstoreError("Time-Stamp response contains no hashed message")
        }
        _ = try Self.next(&tstInfo)  // serialNumber
        genTime = Self.date(try GeneralizedTime(derEncoded: Self.next(&tstInfo)))
    }

    /// `pkcs7.Verify` for the single signer: the signer certificate must be
    /// among the token's certificates, the signed attributes' message digest
    /// must match the content, and the signature must verify.
    func verifySignature() throws {
        guard let signer = signerCertificate else {
            throw SigstoreError("pkcs7: No certificate for signer")
        }
        var signed = content
        if let signedAttributes {
            guard let messageDigestAttribute else {
                throw SigstoreError("pkcs7: attribute type not in attributes")
            }
            guard let digest = Self.digest(content, algorithm: digestAlgorithm) else {
                throw SigstoreError("pkcs7: unsupported digest algorithm")
            }
            guard digest == messageDigestAttribute else {
                throw SigstoreError("pkcs7: Message digest mismatch")
            }
            signed = signedAttributes
            if let signingTime = signingTimeAttribute,
               signingTime > signer.certificate.notValidAfter || signingTime < signer.certificate.notValidBefore {
                throw SigstoreError("pkcs7: signing time is outside of certificate validity")
            }
        }
        guard let algorithm = signatureAlgorithmForSigner else {
            throw SigstoreError("pkcs7: cannot convert encryption algorithm to signature algorithm")
        }
        guard signer.certificate.publicKey.isValidSignature(
            signature, for: signed, signatureAlgorithm: algorithm)
        else {
            throw SigstoreError("x509: ECDSA verification failure")
        }
    }

    /// The certificate matching the signer's issuer and serial number.
    var signerCertificate: ParsedCertificate? {
        certificates.first { certificate in
            guard let tbs = try? Self.children(DER.parse(certificate.certificate.tbsCertificateBytes)) else {
                return false
            }
            let fields = tbs.first?.identifier == ASN1Identifier(tagWithNumber: 0, tagClass: .contextSpecific)
                ? Array(tbs.dropFirst()) : tbs
            // serialNumber, signature, issuer
            guard fields.count > 2 else { return false }
            return fields[0].encodedBytes.elementsEqual(signerSerial)
                && fields[2].encodedBytes.elementsEqual(signerIssuer)
        }
    }

    /// `pkcs7.getSignatureAlgorithm`: the signer's signature (or bare key)
    /// algorithm combined with its digest algorithm.
    private var signatureAlgorithmForSigner: Certificate.SignatureAlgorithm? {
        let components = signatureAlgorithm.oidComponents
        let isECDSA = components.starts(with: [1, 2, 840, 10045, 4]) || components == [1, 2, 840, 10045, 2, 1]
        let isRSA = components.starts(with: [1, 2, 840, 113_549, 1, 1])
        if components == [1, 3, 101, 112] { return .ed25519 }
        switch digestAlgorithm {
        case Self.sha256: return isECDSA ? .ecdsaWithSHA256 : (isRSA ? .sha256WithRSAEncryption : nil)
        case Self.sha384: return isECDSA ? .ecdsaWithSHA384 : (isRSA ? .sha384WithRSAEncryption : nil)
        case Self.sha512: return isECDSA ? .ecdsaWithSHA512 : (isRSA ? .sha512WithRSAEncryption : nil)
        case Self.sha1: return isRSA ? .sha1WithRSAEncryption : nil
        default: return nil
        }
    }

    static func digest(_ bytes: some DataProtocol, algorithm: ASN1ObjectIdentifier) -> [UInt8]? {
        switch algorithm {
        case sha256: return Array(SHA256.hash(data: bytes))
        case sha384: return Array(SHA384.hash(data: bytes))
        case sha512: return Array(SHA512.hash(data: bytes))
        case sha1: return Array(Insecure.SHA1.hash(data: bytes))
        default: return nil
        }
    }

    // MARK: DER helpers

    private static func node(_ node: ASN1Node, _ what: String) throws -> ASN1Node {
        guard case .constructed = node.content else { throw SigstoreError("invalid \(what)") }
        return node
    }

    static func children(_ node: ASN1Node) throws -> [ASN1Node] {
        guard case .constructed(let nodes) = node.content else {
            throw SigstoreError("asn1: structure error: expected constructed value")
        }
        return Array(nodes)
    }

    private static func next(_ nodes: inout [ASN1Node]) throws -> ASN1Node {
        guard !nodes.isEmpty else { throw SigstoreError("asn1: structure error: sequence truncated") }
        return nodes.removeFirst()
    }

    private static func algorithm(_ node: ASN1Node) throws -> ASN1ObjectIdentifier {
        guard let first = try children(node).first else { throw SigstoreError("asn1: missing algorithm") }
        return try ASN1ObjectIdentifier(derEncoded: first)
    }

    static func date(_ time: GeneralizedTime) -> Date {
        let seconds = RFC3339.epochSeconds(
            year: time.year, month: time.month, day: time.day,
            hour: time.hours, minute: time.minutes, second: time.seconds)
        return Date(timeIntervalSince1970: TimeInterval(seconds) + time.fractionalSeconds)
    }

    private static func date(_ time: UTCTime) -> Date {
        let seconds = RFC3339.epochSeconds(
            year: time.year, month: time.month, day: time.day,
            hour: time.hours, minute: time.minutes, second: time.seconds)
        return Date(timeIntervalSince1970: TimeInterval(seconds))
    }
}
