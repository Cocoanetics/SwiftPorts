import SigstoreKit

/// Where `gh attestation verify` gets the Public Good and GitHub trusted
/// roots when no `--custom-trusted-root` is given.
protocol TrustedRootSource: Sendable {
    func trustedRoot(_ repository: TUFRepository) async throws -> TrustedRoot
}
