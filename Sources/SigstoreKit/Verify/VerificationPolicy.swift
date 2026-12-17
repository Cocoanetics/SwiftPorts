import Foundation

/// sigstore-go's `PolicyBuilder` as gh builds it: the artifact digest the
/// attestation must name as a subject, and the identity its signing
/// certificate must have.
public struct VerificationPolicy: Sendable, Equatable {
    /// `sha256` or `sha512`.
    public var artifactDigestAlgorithm: String
    public var artifactDigest: Data
    public var certificateIdentity: CertificateIdentity

    public init(artifactDigestAlgorithm: String, artifactDigest: Data, certificateIdentity: CertificateIdentity) {
        self.artifactDigestAlgorithm = artifactDigestAlgorithm
        self.artifactDigest = artifactDigest
        self.certificateIdentity = certificateIdentity
    }
}
