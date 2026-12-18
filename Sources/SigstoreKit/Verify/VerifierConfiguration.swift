import Foundation

/// What a verifier requires of a bundle — sigstore-go's `VerifierConfig`
/// as built by its `With…` options. A nil threshold means not required.
public struct VerifierConfiguration: Sendable, Equatable {
    /// `WithSignedTimestamps`: RFC 3161 timestamps from trusted TSAs.
    public var signedTimestampThreshold: Int?
    /// `WithObserverTimestamps`: RFC 3161 timestamps and/or log
    /// integrated times, counted together.
    public var observerTimestampThreshold: Int?
    /// `WithTransparencyLog`: verified entries from distinct Rekor logs.
    public var transparencyLogThreshold: Int?
    /// `WithSignedCertificateTimestamps`: SCTs from distinct CT logs.
    public var signedCertificateTimestampThreshold: Int?

    public init(
        signedTimestampThreshold: Int? = nil,
        observerTimestampThreshold: Int? = nil,
        transparencyLogThreshold: Int? = nil,
        signedCertificateTimestampThreshold: Int? = nil
    ) {
        self.signedTimestampThreshold = signedTimestampThreshold
        self.observerTimestampThreshold = observerTimestampThreshold
        self.transparencyLogThreshold = transparencyLogThreshold
        self.signedCertificateTimestampThreshold = signedCertificateTimestampThreshold
    }

    /// gh's Sigstore Public Good verifier: an SCT, a log entry and an
    /// observer timestamp.
    public static let publicGood = VerifierConfiguration(
        observerTimestampThreshold: 1, transparencyLogThreshold: 1, signedCertificateTimestampThreshold: 1)

    /// gh's verifier for GitHub's own Sigstore instance: an RFC 3161
    /// timestamp.
    public static let gitHub = VerifierConfiguration(signedTimestampThreshold: 1)

    /// gh's guess for a custom trusted root: an observer timestamp, plus a
    /// log entry when the root lists Rekor logs.
    public static func custom(for trustedRoot: TrustedRoot) -> VerifierConfiguration {
        VerifierConfiguration(
            observerTimestampThreshold: 1,
            transparencyLogThreshold: trustedRoot.rekorLogs.isEmpty ? nil : 1)
    }
}
