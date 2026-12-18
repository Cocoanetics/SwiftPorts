import Crypto
import Foundation
import X509

/// sigstore-go's `verify.Verifier` for the bundles gh verifies (a DSSE
/// envelope signed with a Fulcio certificate):
///
/// 1. Rekor entries: signed entry timestamp, inclusion proof against the
///    signed checkpoint, and the logged signature / certificate / payload
///    hash matching the bundle.
/// 2. Observer timestamps: RFC 3161 timestamps and/or log integrated times.
/// 3. The leaf certificate chains to a trusted Fulcio CA for code signing
///    at every verified timestamp, and carries the required SCTs.
/// 4. The DSSE signature verifies with the leaf key, and the in-toto
///    statement names the artifact digest as a subject.
/// 5. The certificate identity matches the policy.
public struct SigstoreVerifier: Sendable {
    public let trustedRoot: TrustedRoot
    public let configuration: VerifierConfiguration

    public init(trustedRoot: TrustedRoot, configuration: VerifierConfiguration) throws {
        let config = configuration
        if config.signedTimestampThreshold == nil, config.observerTimestampThreshold == nil {
            throw SigstoreError(
                "when initializing a new Verifier, you must specify at least one of WithObserverTimestamps(), "
                    + "WithSignedTimestamps(), WithIntegratedTimestamps() or WithCurrentTime(), "
                    + "or exclusively specify WithNoObserverTimestamps()")
        }
        for threshold in [config.signedTimestampThreshold, config.observerTimestampThreshold,
                          config.transparencyLogThreshold, config.signedCertificateTimestampThreshold]
        where (threshold ?? 1) < 1 {
            throw SigstoreError("failed to configure verifier: threshold must be at least 1")
        }
        self.trustedRoot = trustedRoot
        self.configuration = configuration
    }

    public func verify(_ bundle: SigstoreBundle, policy: VerificationPolicy) async throws -> VerificationResult {
        var logTimestamps: [VerifiedTimestamp] = []
        if let threshold = configuration.transparencyLogThreshold {
            do {
                logTimestamps = try TransparencyLogVerifier.verify(
                    bundle: bundle, leaf: try leafCertificateOrNil(of: bundle), trustedRoot: trustedRoot,
                    threshold: threshold, trustIntegratedTime: configuration.observerTimestampThreshold != nil)
            } catch {
                throw SigstoreError("failed to verify log inclusion", error)
            }
        }

        let timestamps: [VerifiedTimestamp]
        do {
            timestamps = try await observerTimestamps(bundle, logTimestamps: logTimestamps)
        } catch {
            throw SigstoreError("failed to verify timestamps", error)
        }

        guard let leaf = try leafCertificateOrNil(of: bundle) else {
            throw SigstoreError("failed to verify signature: bundles signed with a public key are not supported")
        }
        let summary: CertificateSummary
        do {
            summary = try CertificateSummary(certificate: leaf.certificate)
        } catch {
            throw SigstoreError("failed to summarize certificate", error)
        }
        var chain: [ParsedCertificate] = []
        for timestamp in timestamps {
            chain = try await verifyLeafCertificate(leaf, at: timestamp.timestamp)
        }
        if let threshold = configuration.signedCertificateTimestampThreshold {
            do {
                try SignedCertificateTimestamps.verify(chain: chain, threshold: threshold, trustedRoot: trustedRoot)
            } catch {
                throw SigstoreError("failed to verify signed certificate timestamp", error)
            }
        }

        guard let envelope = bundle.dsseEnvelope else {
            throw SigstoreError("failed to verify signature: message signature bundles are not supported")
        }
        do {
            try verifyEnvelope(envelope, leaf: leaf, policy: policy)
        } catch {
            throw SigstoreError("failed to verify signature", error)
        }

        let statement: InTotoStatement
        do {
            guard envelope.payloadType == DSSEEnvelope.inTotoPayloadType else {
                throw SigstoreError("validation error: unsupported media type")
            }
            do {
                statement = try InTotoStatement(json: envelope.payload)
            } catch {
                throw SigstoreError("validation error: invalid attestation: decoding json")
            }
        } catch {
            throw SigstoreError("failed to fetch envelope statement", error)
        }

        do {
            try policy.certificateIdentity.verify(summary)
        } catch {
            throw SigstoreError(
                "failed to verify certificate identity: no matching CertificateIdentity found, last error", error)
        }
        return VerificationResult(
            statement: statement, certificate: summary, verifiedTimestamps: timestamps,
            verifiedIdentity: policy.certificateIdentity)
    }

    /// `Verifier.VerifyObserverTimestamps`.
    private func observerTimestamps(
        _ bundle: SigstoreBundle, logTimestamps: [VerifiedTimestamp]
    ) async throws -> [VerifiedTimestamp] {
        var verified: [VerifiedTimestamp] = []
        if let threshold = configuration.signedTimestampThreshold {
            let (timestamps, errors) = try await signedTimestamps(bundle)
            guard timestamps.count >= threshold else {
                throw SigstoreError(
                    "threshold not met for verified signed timestamps: \(timestamps.count) < \(threshold); error: "
                        + errors.map(\.message).joined(separator: "\n"))
            }
            verified += timestamps
        }
        if let threshold = configuration.observerTimestampThreshold {
            let (timestamps, errors) = try await signedTimestamps(bundle)
            let count = timestamps.count + logTimestamps.count
            guard count >= threshold else {
                throw SigstoreError(
                    "threshold not met for verified signed & log entry integrated timestamps: \(count) < "
                        + "\(threshold); error: "
                        + errors.map(\.message).joined(separator: "\n"))
            }
            verified += logTimestamps + timestamps
        }
        guard !verified.isEmpty else {
            throw SigstoreError("no valid observer timestamps found")
        }
        return verified
    }

    /// `VerifySignedTimestamp`: each RFC 3161 timestamp must verify against
    /// one of the trusted TSAs; one per TSA counts.
    private func signedTimestamps(_ bundle: SigstoreBundle) async throws -> ([VerifiedTimestamp], [SigstoreError]) {
        let tokens = bundle.signedTimestamps
        guard tokens.count <= Limits.maxAllowedTimestamps else {
            throw SigstoreError("too many signed timestamps: \(tokens.count) > \(Limits.maxAllowedTimestamps)")
        }
        let signature = bundle.signatureBytes
        var verified: [VerifiedTimestamp] = []
        var errors: [SigstoreError] = []
        for token in tokens {
            var authorityErrors: [String] = []
            var result: VerifiedTimestamp?
            for authority in trustedRoot.timestampingAuthorities {
                do {
                    let time = try await authority.verify(token, signature: signature)
                    result = VerifiedTimestamp(type: "TimestampAuthority", uri: authority.uri, timestamp: time)
                    break
                } catch {
                    authorityErrors.append(SigstoreError.text(of: error))
                }
            }
            guard let result else {
                errors.append(SigstoreError(
                    "unable to verify signed timestamps: " + authorityErrors.joined(separator: "\n")))
                continue
            }
            if verified.contains(where: { $0.uri == result.uri }) {
                errors.append(SigstoreError("duplicate timestamps from the same authority, ignoring \(result.uri)"))
                continue
            }
            verified.append(result)
        }
        return (verified, errors)
    }

    /// `verifyLeafCertificate`: the first trusted CA that validates the
    /// leaf at `time`.
    private func verifyLeafCertificate(_ leaf: ParsedCertificate, at time: Date) async throws -> [ParsedCertificate] {
        for authority in trustedRoot.certificateAuthorities {
            if let chain = try? await authority.verify(leaf, at: time) {
                return chain
            }
        }
        throw SigstoreError("failed to verify leaf certificate: leaf certificate verification failed")
    }

    /// DSSE signature over the pre-authentication encoding with the leaf
    /// key, then the statement's subjects must include the artifact digest
    /// (`verifyEnvelopeWithArtifactDigests`).
    private func verifyEnvelope(_ envelope: DSSEEnvelope, leaf: ParsedCertificate, policy: VerificationPolicy) throws {
        guard envelope.signatures.count == 1 else {
            throw SigstoreError("exactly one signature is required")
        }
        let key = leaf.certificate.publicKey
        var algorithms = [TransparencyLogVerifier.defaultAlgorithm(for: key)]
        // Old clients signed with SHA-256 whatever the curve.
        if P384.Signing.PublicKey(key) != nil || P521.Signing.PublicKey(key) != nil {
            algorithms.append(.ecdsaWithSHA256)
        }
        let message = envelope.preAuthenticationEncoding
        let signature = envelope.signatures[0].sig
        let verified = algorithms.contains { key.isValidSignature(signature, for: message, signatureAlgorithm: $0) }
        guard verified else {
            throw SigstoreError("could not verify envelope: failed to verify signature")
        }

        let subjects: [(name: String, digest: [String: String])]
        do {
            subjects = try Self.summarizeSubjects(envelope)
        } catch {
            throw SigstoreError("could not verify artifact: unable to extract statement from envelope", error)
        }
        if subjects.count > Limits.maxAllowedSubjects {
            throw SigstoreError("too many subjects: \(subjects.count) > \(Limits.maxAllowedSubjects)")
        }
        if let crowded = subjects.first(where: { $0.digest.count > Limits.maxAllowedSubjectDigests }) {
            throw SigstoreError("too many digests: \(crowded.digest.count) > \(Limits.maxAllowedSubjectDigests)")
        }
        var subjectDigests: [String: [Data]] = [:]
        for subject in subjects {
            for (algorithm, hex) in subject.digest {
                guard let digest = Data(hex: hex) else {
                    throw SigstoreError("could not verify artifact: unable to decode subject digest: encoding/hex: "
                        + "invalid byte")
                }
                subjectDigests[algorithm, default: []].append(digest)
            }
        }
        guard let digests = subjectDigests[policy.artifactDigestAlgorithm] else {
            throw SigstoreError("provided artifact digests does not match digests in statement")
        }
        guard digests.contains(policy.artifactDigest) else {
            throw SigstoreError("provided artifact digest does not match any digest in statement")
        }
    }

    /// `summarizeStatement`: the subjects of an in-toto statement, read
    /// with `encoding/json`'s leniency (unknown fields ignored, keys
    /// matched case-insensitively when no exact match exists).
    static func summarizeSubjects(_ envelope: DSSEEnvelope) throws -> [(name: String, digest: [String: String])] {
        guard envelope.payloadType == DSSEEnvelope.inTotoPayloadType else {
            throw SigstoreError("unsupported DSSE payload type: \(envelope.payloadType)")
        }
        let statement: JSONValue
        do {
            statement = try JSONValue.parse(envelope.payload)
        } catch {
            throw SigstoreError("parsing in-toto statement", error)
        }
        guard let members = statement.objectValue else {
            throw SigstoreError("parsing in-toto statement: json: cannot unmarshal into Go value of type struct")
        }
        func field(_ object: [String: JSONValue], _ name: String) -> JSONValue? {
            object[name] ?? object.first { $0.key.lowercased() == name.lowercased() }?.value
        }
        guard let subjectValue = field(members, "subject"), subjectValue != .null else { return [] }
        guard let subjects = subjectValue.arrayValue else {
            throw SigstoreError("parsing in-toto statement: json: cannot unmarshal subject")
        }
        return try subjects.map { subject in
            guard let object = subject.objectValue else {
                if subject == .null { return ("", [:]) }
                throw SigstoreError("parsing in-toto statement: json: cannot unmarshal subject")
            }
            let name = field(object, "name")?.stringValue ?? ""
            var digest: [String: String] = [:]
            if let digestValue = field(object, "digest"), digestValue != .null {
                guard let digestMembers = digestValue.objectValue else {
                    throw SigstoreError("parsing in-toto statement: json: cannot unmarshal digest")
                }
                for (algorithm, value) in digestMembers {
                    guard let hex = value.stringValue else {
                        throw SigstoreError("parsing in-toto statement: json: cannot unmarshal digest value")
                    }
                    digest[algorithm] = hex
                }
            }
            return (name, digest)
        }
    }

    private func leafCertificateOrNil(of bundle: SigstoreBundle) throws -> ParsedCertificate? {
        guard let der = bundle.verificationMaterial?.leafCertificateBytes else { return nil }
        do {
            return try ParsedCertificate(der: der)
        } catch {
            throw SigstoreError("validation error", error)
        }
    }
}
