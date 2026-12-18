import Crypto
import Foundation
import X509

/// sigstore-go's `verify.VerifyTlogEntry` for Rekor v1 entries: each
/// entry's signed entry timestamp, inclusion proof and checkpoint are
/// checked against the trusted root's logs, and the logged signature,
/// certificate and payload hash must be the bundle's own.
enum TransparencyLogVerifier {
    /// Verifies the bundle's entries and returns the integrated times of
    /// the ones with a verified inclusion promise, one per log, when
    /// `trustIntegratedTime` is set.
    static func verify(
        bundle: SigstoreBundle,
        leaf: ParsedCertificate?,
        trustedRoot: TrustedRoot,
        threshold: Int,
        trustIntegratedTime: Bool
    ) throws -> [VerifiedTimestamp] {
        let entries: [TransparencyLogEntry.Parsed]
        do {
            entries = try bundle.tlogEntries()
        } catch {
            throw SigstoreError("failed to retrieve transparency log entries", error)
        }
        if entries.count > Limits.maxAllowedTlogEntries {
            throw SigstoreError("too many tlog entries: \(entries.count) > \(Limits.maxAllowedTlogEntries)")
        }
        for (index, entry) in entries.enumerated() {
            for other in entries[(index + 1)...]
            where other.logKeyID == entry.logKeyID && other.entry.logIndex == entry.entry.logIndex {
                throw SigstoreError("duplicate tlog entries found")
            }
        }

        let signature = bundle.signatureBytes
        var verifiedLogs: Set<Data> = []
        var timestamped: Set<Data> = []
        var timestamps: [VerifiedTimestamp] = []
        for entry in entries {
            guard let log = trustedRoot.rekorLogs[entry.logKeyID.hexString] else {
                continue  // entries the trusted root cannot verify are skipped
            }
            if !entry.hasInclusionPromise, !entry.hasInclusionProof {
                throw SigstoreError("entry must contain an inclusion proof and/or promise")
            }
            if entry.hasInclusionPromise {
                guard (try? verifySignedEntryTimestamp(entry, log: log)) != nil else { continue }
            }
            if let proof = entry.entry.inclusionProof {
                guard hasRekorV1SignedTreeHead(proof) else {
                    throw SigstoreError("Rekor v2 entries are not supported")
                }
                try verifyInclusion(entry, proof: proof, log: log)
            }

            guard entry.body.signature == signature else {
                throw SigstoreError("transparency log signature does not match")
            }
            guard let leaf, let logged = try? ParsedCertificate(pem: entry.body.verifierPEM),
                  logged.der == leaf.der
            else {
                throw SigstoreError("transparency log certificate does not match")
            }
            switch bundle.content {
            case .dsseEnvelope(let envelope):
                guard let loggedHash = entry.body.payloadHash else {
                    throw SigstoreError("transparency log rekor v1 entry is not a dsse_v001 or intoto_v002 entry")
                }
                let payloadHash = Data(SHA256.hash(data: envelope.payload))
                guard payloadHash == loggedHash else {
                    throw SigstoreError(
                        "transparency log dsse/intoto entry payload hash \(loggedHash.hexString) does not match "
                            + "envelope payload hash \(payloadHash.hexString)")
                }
            case .messageSignature:
                throw SigstoreError("message signature bundles are not supported")
            case nil:
                throw SigstoreError("bundle must contain either a message signature or an envelope")
            }
            if let integratedTime = entry.integratedTime,
               integratedTime > leaf.certificate.notValidAfter || integratedTime < leaf.certificate.notValidBefore {
                throw SigstoreError("integrated time outside certificate validity")
            }

            verifiedLogs.insert(entry.logKeyID)
            if trustIntegratedTime, entry.hasInclusionPromise, !timestamped.contains(entry.logKeyID) {
                timestamped.insert(entry.logKeyID)
                timestamps.append(VerifiedTimestamp(
                    type: "Tlog", uri: log.baseURL,
                    timestamp: entry.integratedTime ?? Date(timeIntervalSince1970: 0)))
            }
        }
        guard verifiedLogs.count >= threshold else {
            throw SigstoreError("not enough verified log entries from transparency log: \(verifiedLogs.count) < "
                + "\(threshold)")
        }
        return timestamps
    }

    /// `tlog.VerifySET`: an ECDSA signature by the log over the canonical
    /// JSON of `{body, integratedTime, logID, logIndex}`, by a key valid at
    /// the integrated time.
    static func verifySignedEntryTimestamp(_ entry: TransparencyLogEntry.Parsed, log: TransparencyLog) throws {
        guard let start = log.validityPeriodStart else {
            throw SigstoreError("rekor validity period start time not set")
        }
        let integrated = Date(timeIntervalSince1970: TimeInterval(entry.entry.integratedTime))
        if start > integrated || (log.validityPeriodEnd.map { $0 < integrated } ?? false) {
            throw SigstoreError("rekor log public key not valid at payload integrated time")
        }
        let body = entry.entry.canonicalizedBody?.base64EncodedString() ?? ""
        let payload = "{\"body\":\(JSONText.goString(body, escapeHTML: false)),"
            + "\"integratedTime\":\(entry.entry.integratedTime),"
            + "\"logID\":\"\(entry.logKeyID.hexString)\","
            + "\"logIndex\":\(entry.entry.logIndex)}"
        guard log.keyDetails.hasPrefix("PKIX_ECDSA") else {
            throw SigstoreError("unsupported public key type")
        }
        guard verify(entry.entry.signedEntryTimestamp ?? Data(), over: Data(payload.utf8), with: log.publicKey) else {
            throw SigstoreError("unable to verify SET")
        }
    }

    /// `hasRekorV1STH`: the checkpoint origin ends in ` - <tree ID>`.
    static func hasRekorV1SignedTreeHead(_ proof: TransparencyLogEntry.InclusionProof) -> Bool {
        let lines = (proof.checkpoint ?? "").split(separator: "\n", omittingEmptySubsequences: false)
        guard lines.count >= 4 else { return false }
        return lines[0].range(of: #".* - [0-9]+$"#, options: .regularExpression) != nil
    }

    /// `tlog.VerifyInclusion`: the body's leaf hash proves into the
    /// proof's root, and the log's signed checkpoint commits to that root.
    static func verifyInclusion(
        _ entry: TransparencyLogEntry.Parsed, proof: TransparencyLogEntry.InclusionProof, log: TransparencyLog
    ) throws {
        let leafHash = MerkleInclusionProof.leafHash(entry.entry.canonicalizedBody ?? Data())
        try MerkleInclusionProof.verify(
            index: UInt64(bitPattern: proof.logIndex), size: UInt64(bitPattern: proof.treeSize),
            leafHash: leafHash, proof: proof.hashes, root: proof.rootHash)
        let checkpoint: SignedCheckpoint
        do {
            checkpoint = try SignedCheckpoint(proof.checkpoint ?? "")
        } catch {
            throw SigstoreError("unmarshalling log entry checkpoint to SignedCheckpoint", error)
        }
        guard checkpoint.isValid(publicKeyDER: log.publicKeyDER, publicKey: log.publicKey) else {
            throw SigstoreError("signature on checkpoint did not verify")
        }
        guard checkpoint.rootHash == proof.rootHash else {
            throw SigstoreError(
                "proof root hash does not match signed tree head, expected \(proof.rootHash.hexString) got "
                    + "\(checkpoint.rootHash.hexString)")
        }
    }

    /// A signature by a log or CT key over `message`, hashed the way the
    /// key type expects (SHA-256 for P-256 and RSA, SHA-384 for P-384,
    /// SHA-512 for P-521, none for Ed25519).
    static func verify(_ signature: Data, over message: Data, with key: Certificate.PublicKey) -> Bool {
        key.isValidSignature(signature, for: message, signatureAlgorithm: defaultAlgorithm(for: key))
    }

    /// sigstore's `LoadDefaultVerifier` hash choice for a key.
    static func defaultAlgorithm(for key: Certificate.PublicKey) -> Certificate.SignatureAlgorithm {
        if P256.Signing.PublicKey(key) != nil { return .ecdsaWithSHA256 }
        if P384.Signing.PublicKey(key) != nil { return .ecdsaWithSHA384 }
        if P521.Signing.PublicKey(key) != nil { return .ecdsaWithSHA512 }
        if Curve25519.Signing.PublicKey(key) != nil { return .ed25519 }
        return .sha256WithRSAEncryption
    }
}
