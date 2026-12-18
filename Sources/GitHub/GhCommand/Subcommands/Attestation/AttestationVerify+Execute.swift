import ArgumentParser
import Foundation
import JqKit
import ShellKit
import SigstoreKit

extension AttestationVerify {
    /// The whole command in upstream's order — flag checks, auth, policy,
    /// digest, attestations, verification, output — with its I/O
    /// injectable. Messages and exit codes are upstream's; returns the exit
    /// code to throw, or nil on success.
    func execute(
        logger: AttestationLogger,
        apiClient: () async throws -> AttestationAPIClient,
        trustedRoots: TrustedRootSource,
        localTimeZone: TimeZone,
        digest: ((String, String) async throws -> DigestedArtifact)? = nil,
        registry: OCIRegistryClient = OCIRegistryClient()
    ) async throws -> ExitCode? {
        func fail(_ message: String) -> ExitCode {
            logger.error(message + "\n")
            return ExitCode(1)
        }

        // Flag values pflag rejects while parsing.
        guard ["sha256", "sha512"].contains(digestAlgorithm) else {
            return fail("invalid argument \"\(digestAlgorithm)\" for \"-d, --digest-alg\" flag: valid values are "
                + "{sha256|sha512}")
        }
        if let format, format != "json" {
            return fail("invalid argument \"\(format)\" for \"--format\" flag: valid values are {json}")
        }
        // cmdutil.ExactArgs(1, …)
        if artifacts.count > 1 { return fail("too many arguments") }
        guard let artifactPath = artifacts.first else {
            return fail("must specify file path or container image URI, as well as one of --owner or --repo")
        }
        // The auth check, skipped when --bundle is set.
        var client: AttestationAPIClient?
        if bundle == nil {
            client = try await apiClient()
        }
        // Flag groups.
        if owner != nil, repo != nil {
            return fail("if any flags in the group [owner repo] are set none of the others can be; [owner repo] were "
                + "all set")
        }
        if owner == nil, repo == nil {
            return fail("at least one of the flags in the group [owner repo] is required")
        }
        let identityFlags = [
            ("cert-identity", certIdentity), ("cert-identity-regex", certIdentityRegex),
            ("signer-repo", signerRepo), ("signer-workflow", signerWorkflow)
        ].filter { $0.1 != nil }.map(\.0)
        if identityFlags.count > 1 {
            return fail("if any flags in the group [cert-identity cert-identity-regex signer-repo signer-workflow] "
                + "are set none of the others can be; [\(identityFlags.sorted().joined(separator: " "))] were all set")
        }
        // AreFlagsValid
        let repoValue = repo ?? "", signerRepoValue = signerRepo ?? ""
        if !repoValue.isEmpty, repoValue.split(separator: "/", omittingEmptySubsequences: false).count != 2 {
            return fail("invalid value provided for repo: \(repoValue)")
        }
        if !signerRepoValue.isEmpty,
           signerRepoValue.split(separator: "/", omittingEmptySubsequences: false).count != 2 {
            return fail("invalid value provided for signer-repo: \(signerRepoValue)")
        }
        guard (1...1000).contains(limit) else {
            return fail("limit \(limit) not allowed, must be between 1 and 1000")
        }
        if bundleFromOCI, !artifactPath.hasPrefix("oci://") {
            return fail("bundle-from-oci flag can only be used with OCI artifact paths")
        }
        if bundleFromOCI, let bundle, !bundle.isEmpty {
            return fail("bundle-from-oci flag cannot be used with bundle-path flag")
        }
        if let hostname {
            if hostname.trimmingCharacters(in: .whitespaces).isEmpty {
                return fail("error parsing hostname: a value for hostname is required")
            }
            if hostname.contains("/") || hostname.contains(":") {
                return fail("error parsing hostname: invalid hostname")
            }
        }
        if jq != nil, format != "json" {
            return fail("cannot use `--jq` without specifying `--format json`")
        }

        let host = hostname ?? Shell.env("GH_HOST").flatMap { $0.isEmpty ? nil : $0 } ?? "github.com"
        if let unsupported = AttestationHost.unsupportedReason(host) {
            return fail(unsupported)
        }

        let verifier: AttestationVerifier
        do {
            verifier = try await AttestationVerifier.make(
                customTrustedRootPath: customTrustedRoot.map(GoPath.clean) ?? "",
                noPublicGood: noPublicGood, logger: logger, trustedRoots: trustedRoots)
        } catch {
            return fail("error creating Sigstore verifier: \(AttestationError.text(of: error))")
        }

        do {
            try await verify(
                artifactPath: artifactPath, host: host, client: client, verifier: verifier, logger: logger,
                localTimeZone: localTimeZone, digest: digest ?? {
                    try await DigestedArtifact.digest($0, algorithm: $1, registry: registry)
                }, registry: registry)
            return nil
        } catch {
            return fail("\nError: \(AttestationError.text(of: error))")
        }
    }

    /// `runVerify`.
    private func verify(
        artifactPath: String,
        host: String,
        client: AttestationAPIClient?,
        verifier: AttestationVerifier,
        logger: AttestationLogger,
        localTimeZone: TimeZone,
        digest: (String, String) async throws -> DigestedArtifact,
        registry: OCIRegistryClient
    ) async throws {
        var options = EnforcementCriteria.Options()
        options.owner = owner ?? ""
        options.repo = repo ?? ""
        options.predicateType = predicateType
        options.denySelfHostedRunner = denySelfHostedRunners
        options.san = certIdentity ?? ""
        options.sanRegex = certIdentityRegex ?? ""
        options.signerRepo = signerRepo ?? ""
        options.signerWorkflow = signerWorkflow ?? ""
        options.oidcIssuer = certOIDCIssuer
        options.signerDigest = signerDigest ?? ""
        options.sourceRef = sourceRef ?? ""
        options.sourceDigest = sourceDigest ?? ""
        options.hostname = host

        let criteria: EnforcementCriteria
        do {
            criteria = try EnforcementCriteria(options)
        } catch {
            logger.println(logger.red("✗ Failed to build verification policy"))
            throw error
        }
        do {
            try criteria.validate()
        } catch {
            logger.println(logger.red("✗ Invalid verification policy"))
            throw error
        }

        let artifact: DigestedArtifact
        do {
            artifact = try await digest(artifactPath, digestAlgorithm)
        } catch {
            logger.printf(logger.red("✗ Loading digest for \(artifactPath) failed\n"))
            throw error
        }
        logger.printf("Loaded digest \(artifact.digestWithAlgorithm) for \(artifact.url)\n")

        let attestations = try await loadAttestations(
            artifact: artifact, client: client, logger: logger, registry: registry)

        logger.println("\nThe following policy criteria will be enforced:")
        logger.println(criteria.policyInformation())

        // verifyAttestations
        let identity: CertificateIdentity
        do {
            identity = try criteria.certificateIdentity()
        } catch {
            logger.println(logger.red("✗ Failed to build Sigstore verification policy"))
            throw error
        }
        let policy = VerificationPolicy(
            artifactDigestAlgorithm: artifact.algorithm,
            artifactDigest: artifact.digestBytes,
            certificateIdentity: identity)
        let results: [AttestationVerifier.Result]
        do {
            results = try await verifier.verify(attestations, policy: policy)
        } catch {
            logger.println(logger.red("✗ Sigstore verification failed"))
            throw error
        }
        let verified: [AttestationVerifier.Result]
        do {
            verified = try Self.verifyExtensions(results, criteria: criteria)
        } catch {
            logger.println(logger.red("✗ Policy verification failed"))
            throw error
        }

        logger.println(logger.green("✓ Verification succeeded!\n"))

        if format == "json" {
            let json = "[" + verified.map { $0.json(localTimeZone: localTimeZone) }.joined(separator: ",") + "]\n"
            if let jq {
                do {
                    for line in try Jq.evalString(filter: jq, on: Data(json.utf8)) {
                        logger.out(line + "\n")
                    }
                } catch {
                    logger.println(logger.red("✗ Failed to write JSON output"))
                    throw AttestationError((error as? JqError)?.message ?? AttestationError.text(of: error))
                }
            } else {
                logger.out(json)
            }
            return
        }

        logger.printf("The following \(verified.count == 1 ? "1 attestation" : "\(verified.count) attestations") "
            + "matched the policy criteria\n\n")
        for (index, result) in verified.enumerated() {
            let extensions = result.verificationResult.certificate?.extensions ?? FulcioExtensions()
            guard let build = Self.attestationDetail(extensions.buildConfigURI) else {
                logger.println(logger.red("failed to parse build config URI"))
                throw AttestationError("no match found for org and repo: \(extensions.buildConfigURI)")
            }
            guard let signer = Self.attestationDetail(extensions.buildSignerURI) else {
                logger.println(logger.red("failed to parse build signer URI"))
                throw AttestationError("no match found for org and repo: \(extensions.buildSignerURI)")
            }
            logger.printf("- Attestation #\(index + 1)\n")
            logger.printBulletPoints([
                ("  - Build repo", build.repository),
                ("  - Build workflow", build.workflow),
                ("  - Signer repo", signer.repository),
                ("  - Signer workflow", signer.workflow)
            ])
        }
    }

    /// `getAttestations`: from the API (filtered there by predicate type
    /// and to user-initiated attestations), or from `--bundle` and then
    /// filtered locally.
    private func loadAttestations(
        artifact: DigestedArtifact, client: AttestationAPIClient?, logger: AttestationLogger,
        registry: OCIRegistryClient
    ) async throws -> [Attestation] {
        if bundleFromOCI {
            let attestations: [Attestation]
            do { attestations = try await registry.attestations(artifact) }
            catch {
                logger.println(logger.red("✗ Loading attestations from OCI registry failed"))
                throw error
            }
            let filtered: [Attestation]
            do { filtered = try Attestation.filter(attestations, predicateType: predicateType) }
            catch {
                logger.println(logger.red(AttestationError.text(of: error)))
                throw error
            }
            let count = attestations.count == 1 ? "1 attestation" : "\(attestations.count) attestations"
            logger.println("Loaded \(count) from OCI registry")
            return filtered
        }
        guard let bundle else {
            guard let client else {
                logger.println(logger.red("✗ No APIClient provided"))
                throw AttestationError("✗ No APIClient provided")
            }
            var params = AttestationAPIClient.FetchParams(digest: artifact.digestWithAlgorithm, limit: limit)
            params.owner = owner ?? ""
            params.repo = repo ?? ""
            params.predicateType = predicateType
            params.initiator = "user"
            let attestations: [Attestation]
            do {
                attestations = try await client.attestations(params)
            } catch let error as AttestationError where error == .noAttestationsFound {
                logger.printf(logger.red("✗ No attestations found for subject \(artifact.digestWithAlgorithm)\n"))
                throw error
            } catch {
                logger.println(logger.red("✗ Loading attestations from GitHub API failed"))
                throw error
            }
            let loaded = attestations.count == 1 ? "1 attestation" : "\(attestations.count) attestations"
            logger.println("Loaded \(loaded) from GitHub API")
            return attestations
        }
        let path = GoPath.clean(bundle)
        let attestations: [Attestation]
        do {
            attestations = try await Attestation.local(path: path)
        } catch {
            logger.println(logger.red("Loaded 0 attestations from \(path)"))
            throw error
        }
        let filtered: [Attestation]
        do {
            filtered = try Attestation.filter(attestations, predicateType: predicateType)
        } catch {
            logger.println(logger.red(AttestationError.text(of: error)))
            throw error
        }
        logger.println("Loaded \(attestations.count) attestations from \(path)")
        return filtered
    }

    /// `verification.VerifyCertExtensions`: the results whose certificate
    /// matches the policy; when none does, the last mismatch.
    static func verifyExtensions(
        _ results: [AttestationVerifier.Result], criteria: EnforcementCriteria
    ) throws -> [AttestationVerifier.Result] {
        guard !results.isEmpty else { throw AttestationError("no attestations processing results") }
        var verified: [AttestationVerifier.Result] = []
        var lastError: Error?
        for result in results {
            do {
                try criteria.verifyExtensions(
                    of: result.verificationResult.certificate?.extensions ?? FulcioExtensions())
                verified.append(result)
            } catch {
                lastError = error
            }
        }
        if verified.isEmpty, let lastError { throw lastError }
        return verified
    }

    /// `extractAttestationDetail`: `owner/repo` and the workflow path from
    /// a `https://github.com/owner/repo/<workflow>` URI.
    static func attestationDetail(_ uri: String) -> (repository: String, workflow: String)? {
        guard let repository = firstGroup(#"https://github\.com/([^/]+/[^/]+)/"#, in: uri),
              let workflow = firstGroup(#"https://github\.com/[^/]+/[^/]+/(.+)"#, in: uri)
        else { return nil }
        return (repository, workflow)
    }

    private static func firstGroup(_ pattern: String, in text: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let range = Range(match.range(at: 1), in: text)
        else { return nil }
        return String(text[range])
    }
}
