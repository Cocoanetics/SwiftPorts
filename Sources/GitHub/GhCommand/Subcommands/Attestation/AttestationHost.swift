import Foundation

/// Which hosts `gh attestation` serves (`auth.IsHostSupported`).
enum AttestationHost {
    /// Why `host` can't be used, or nil for github.com. GitHub Enterprise
    /// Server is unsupported upstream too. GHE.com tenancies need the
    /// tenant's API host and trust domain, which this port's GitHub client
    /// doesn't resolve, so they are refused here instead of failing later.
    static func unsupportedReason(_ host: String) -> String? {
        let normalized = normalize(host)
        if normalized == "github.com" || normalized == "github.localhost" { return nil }
        if normalized.hasSuffix(".ghe.com") {
            return "An unsupported host was detected. Note that this gh port does not yet support GHE.com tenancy "
                + "hosts for attestations"
        }
        return "An unsupported host was detected. Note that gh attestation does not currently support GHES"
    }

    /// go-gh's `normalizeHostname`.
    private static func normalize(_ host: String) -> String {
        let lower = host.lowercased()
        if lower.hasSuffix(".github.com") { return "github.com" }
        if lower.hasSuffix(".github.localhost") { return "github.localhost" }
        return lower
    }
}
