import Foundation
import SigstoreKit

/// gh's `verification.EnforcementCriteria`: what `gh attestation verify`
/// requires of an attestation's certificate and statement, built from its
/// flags (`newEnforcementCriteria`).
struct EnforcementCriteria: Sendable, Equatable {
    static let slsaPredicateV1 = "https://slsa.dev/provenance/v1"
    static let gitHubOIDCIssuer = "https://token.actions.githubusercontent.com"
    static let gitHubRunner = "github-hosted"

    /// Expected Fulcio extension values (`certificate.Summary`); empty
    /// fields are not enforced.
    var certificate = FulcioExtensions()
    var predicateType = ""
    var sanRegex = ""
    var san = ""

    struct Options: Sendable {
        var owner = ""
        var repo = ""
        var predicateType = EnforcementCriteria.slsaPredicateV1
        var denySelfHostedRunner = false
        var san = ""
        var sanRegex = ""
        var signerRepo = ""
        var signerWorkflow = ""
        var oidcIssuer = EnforcementCriteria.gitHubOIDCIssuer
        var signerDigest = ""
        var sourceRef = ""
        var sourceDigest = ""
        var hostname = "github.com"
    }

    /// `newEnforcementCriteria`.
    init(_ options: Options) throws {
        predicateType = options.predicateType
        let owner = options.repo.isEmpty
            ? options.owner
            : String(options.repo.split(separator: "/", omittingEmptySubsequences: false).first ?? "")
        if !options.sanRegex.isEmpty || !options.san.isEmpty {
            sanRegex = options.sanRegex
            san = options.san
        } else if !options.signerRepo.isEmpty {
            sanRegex = Self.gitHubURLRegex(options.signerRepo)
        } else if !options.signerWorkflow.isEmpty {
            sanRegex = try Self.signerWorkflowRegex(hostname: options.hostname, signerWorkflow: options.signerWorkflow)
        } else if !options.repo.isEmpty {
            sanRegex = Self.gitHubURLRegex(options.repo)
        } else {
            sanRegex = Self.gitHubURLRegex(owner)
        }
        certificate.runnerEnvironment = options.denySelfHostedRunner ? Self.gitHubRunner : ""
        if !options.repo.isEmpty {
            certificate.sourceRepositoryURI = Self.gitHubURL(options.repo)
        }
        certificate.sourceRepositoryOwnerURI = Self.gitHubURL(owner)
        certificate.issuer = options.oidcIssuer
        certificate.buildSignerDigest = options.signerDigest
        certificate.sourceRepositoryDigest = options.sourceDigest
        certificate.sourceRepositoryRef = options.sourceRef
    }

    init() {}

    static func gitHubURL(_ ownerOrRepo: String) -> String {
        "https://github.com/\(ownerOrRepo)"
    }

    /// `expandToGitHubURLRegex`: a case-insensitive prefix match.
    static func gitHubURLRegex(_ ownerOrRepo: String) -> String {
        "(?i)^" + quoteMeta(gitHubURL(ownerOrRepo) + "/")
    }

    /// `signerWorkflowRefPattern`: the `@<ref>` ending a workflow SAN — a
    /// `refs/` path or a bare object ID.
    private static let signerWorkflowRefPattern = "@(refs/.*|[0-9a-fA-F]+)"

    /// `validateSignerWorkflow` + `signerWorkflowSANPattern`: an anchored
    /// match on the workflow URL, with an optional ref unless the value
    /// pins one.
    static func signerWorkflowRegex(hostname: String, signerWorkflow: String) throws -> String {
        let url: String
        if matches(#"^[a-zA-Z0-9-]+\.[a-zA-Z0-9-]+.*$"#, signerWorkflow) {
            url = "https://\(signerWorkflow)"
        } else {
            guard !hostname.isEmpty else { throw AttestationError("unknown signer workflow host") }
            url = "https://\(hostname)/\(signerWorkflow)"
        }
        let pattern = "^" + quoteMeta(url)
        if matches(signerWorkflowRefPattern + "$", url) {
            return pattern + "$"
        }
        return pattern + "(" + signerWorkflowRefPattern + ")?$"
    }

    /// Go's `regexp.QuoteMeta`.
    static func quoteMeta(_ text: String) -> String {
        var out = ""
        for character in text {
            if #"\.+*?()|[]{}^$"#.contains(character) { out.append("\\") }
            out.append(character)
        }
        return out
    }

    static func matches(_ pattern: String, _ value: String) -> Bool {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return false }
        return regex.firstMatch(in: value, range: NSRange(value.startIndex..., in: value)) != nil
    }

    /// `EnforcementCriteria.Valid`.
    func validate() throws {
        if certificate.issuer.isEmpty { throw AttestationError("Issuer must be set") }
        if !certificate.runnerEnvironment.isEmpty, certificate.runnerEnvironment != Self.gitHubRunner {
            throw AttestationError("RunnerEnvironment must be set to either \"\" or \(Self.gitHubRunner)")
        }
        if certificate.sourceRepositoryOwnerURI.isEmpty {
            throw AttestationError("SourceRepositoryOwnerURI must be set")
        }
        if predicateType.isEmpty { throw AttestationError("PredicateType must be set") }
        if sanRegex.isEmpty, san.isEmpty { throw AttestationError("SANRegex or SAN must be set") }
    }

    /// `BuildPolicyInformation`.
    func policyInformation() -> String {
        var rows: [(String, String)] = [
            ("- Predicate type must match", predicateType),
            ("- Source Repository Owner URI must match", certificate.sourceRepositoryOwnerURI)
        ]
        if !certificate.sourceRepositoryURI.isEmpty {
            rows.append(("- Source Repository URI must match", certificate.sourceRepositoryURI))
        }
        if !certificate.buildSignerDigest.isEmpty {
            rows.append(("- Build signer digest must match", certificate.buildSignerDigest))
        }
        if !certificate.sourceRepositoryDigest.isEmpty {
            rows.append(("- Source repo digest digest must match", certificate.sourceRepositoryDigest))
        }
        if !certificate.sourceRepositoryRef.isEmpty {
            rows.append(("- Source repo ref must match", certificate.sourceRepositoryRef))
        }
        if !san.isEmpty {
            rows.append(("- Subject Alternative Name must match", san))
        } else if !sanRegex.isEmpty {
            rows.append(("- Subject Alternative Name must match regex", sanRegex))
        }
        rows.append(("- OIDC Issuer must match", certificate.issuer))
        if certificate.runnerEnvironment == Self.gitHubRunner {
            rows.append(("- Action workflow Runner Environment must match ", Self.gitHubRunner))
        }
        return AttestationLogger.alignedRows(rows)
    }

    /// `buildCertificateIdentityOption`: the SAN matcher, any issuer (the
    /// issuer is compared with the extensions afterwards), and the runner
    /// environment.
    func certificateIdentity() throws -> CertificateIdentity {
        var extensions = FulcioExtensions()
        extensions.runnerEnvironment = certificate.runnerEnvironment
        do {
            return try CertificateIdentity(
                subjectAlternativeName: san, subjectAlternativeNameRegexp: sanRegex,
                issuer: "", issuerRegexp: ".*", extensions: extensions)
        } catch let error as SigstoreError {
            throw AttestationError(error.message)
        }
    }

    /// `verifyCertExtensions`: the certificate extensions gh compares
    /// itself, case-insensitively except for the source ref.
    func verifyExtensions(of given: FulcioExtensions) throws {
        let expected = certificate
        func same(_ lhs: String, _ rhs: String) -> Bool { lhs.lowercased() == rhs.lowercased() }
        if !same(expected.sourceRepositoryOwnerURI, given.sourceRepositoryOwnerURI) {
            throw AttestationError(
                "expected SourceRepositoryOwnerURI to be \(expected.sourceRepositoryOwnerURI), got "
                    + "\(given.sourceRepositoryOwnerURI)")
        }
        if !expected.sourceRepositoryURI.isEmpty, !same(expected.sourceRepositoryURI, given.sourceRepositoryURI) {
            throw AttestationError(
                "expected SourceRepositoryURI to be \(expected.sourceRepositoryURI), got \(given.sourceRepositoryURI)")
        }
        if !same(expected.issuer, given.issuer) {
            if given.issuer.hasPrefix(expected.issuer + "/") {
                throw AttestationError(
                    "expected Issuer to be \(expected.issuer), got \(given.issuer) -- if you have a custom OIDC "
                        + "issuer policy for your enterprise, use the --cert-oidc-issuer flag with your expected "
                        + "issuer")
            }
            throw AttestationError("expected Issuer to be \(expected.issuer), got \(given.issuer)")
        }
        if !expected.buildSignerDigest.isEmpty, !same(expected.buildSignerDigest, given.buildSignerDigest) {
            throw AttestationError(
                "expected BuildSignerDigest to be \(expected.buildSignerDigest), got \(given.buildSignerDigest)")
        }
        if !expected.sourceRepositoryDigest.isEmpty,
           !same(expected.sourceRepositoryDigest, given.sourceRepositoryDigest) {
            throw AttestationError(
                "expected SourceRepositoryDigest to be \(expected.sourceRepositoryDigest), got "
                    + "\(given.sourceRepositoryDigest)")
        }
        if !expected.sourceRepositoryRef.isEmpty, expected.sourceRepositoryRef != given.sourceRepositoryRef {
            throw AttestationError(
                "expected SourceRepositoryRef to be \(expected.sourceRepositoryRef), got \(given.sourceRepositoryRef)")
        }
    }
}
