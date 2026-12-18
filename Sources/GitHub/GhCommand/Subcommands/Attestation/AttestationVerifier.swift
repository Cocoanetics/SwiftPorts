import Foundation
import ShellKit
import SigstoreKit

/// gh's `verification.LiveSigstoreVerifier`: one Sigstore verifier per
/// trust domain, picked for each bundle by the organization of its leaf
/// certificate's issuer — `sigstore.dev` (Public Good) or `GitHub, Inc.`
/// (GitHub's instance), or any issuer a `--custom-trusted-root` names.
struct AttestationVerifier: Sendable {
    static let publicGoodIssuerOrg = "sigstore.dev"
    static let gitHubIssuerOrg = "GitHub, Inc."

    let logger: AttestationLogger
    let noPublicGood: Bool
    var publicGood: SigstoreVerifier?
    var gitHub: SigstoreVerifier?
    /// Set when a custom trusted root is in use; keyed by issuer org.
    var custom: [String: SigstoreVerifier]?

    /// One verified attestation: `AttestationProcessingResult`.
    struct Result: Sendable {
        var attestation: Attestation
        var verificationResult: VerificationResult

        func json(localTimeZone: TimeZone) -> String {
            "{\"attestation\":\(attestation.json()),"
                + "\"verificationResult\":\(verificationResult.json(localTimeZone: localTimeZone))}"
        }
    }

    /// `NewLiveSigstoreVerifier`. Without a custom trusted root, the Public
    /// Good and GitHub trusted roots come from `trustedRoots`; one that
    /// fails is skipped with a verbose warning, as upstream.
    static func make(
        customTrustedRootPath: String,
        noPublicGood: Bool,
        logger: AttestationLogger,
        trustedRoots: TrustedRootSource
    ) async throws -> AttestationVerifier {
        var verifier = AttestationVerifier(logger: logger, noPublicGood: noPublicGood)
        if !customTrustedRootPath.isEmpty {
            do {
                verifier.custom = try await customVerifiers(path: customTrustedRootPath, noPublicGood: noPublicGood)
            } catch {
                throw AttestationError("error creating custom verifiers: \(AttestationError.text(of: error))")
            }
            return verifier
        }
        if !noPublicGood {
            do {
                let root = try await trustedRoots.trustedRoot(TUFRepository.publicGood)
                verifier.publicGood = try SigstoreVerifier(trustedRoot: root, configuration: .publicGood)
            } catch {
                logger.verbosePrintf("Warning: failed to initialize Sigstore Public Good verifier: "
                    + "\(AttestationError.text(of: error))\n")
                logger.verbosePrintf("Continuing without Public Good Instance verification\n")
            }
        }
        do {
            let root = try await trustedRoots.trustedRoot(TUFRepository.gitHub)
            verifier.gitHub = try SigstoreVerifier(trustedRoot: root, configuration: .gitHub)
        } catch {
            logger.verbosePrintf("Warning: failed to initialize GitHub verifier: \(AttestationError.text(of: error))\n")
        }
        if verifier.publicGood == nil, verifier.gitHub == nil, (verifier.custom ?? [:]).isEmpty {
            throw AttestationError("no valid Sigstore verifiers could be initialized")
        }
        return verifier
    }

    /// `createCustomVerifiers`: each newline-terminated line of the file is
    /// a trusted root; its CAs' issuer organization decides the policy.
    /// The path resolves against the shell's working directory and passes
    /// its sandbox first.
    private static func customVerifiers(
        path: String, noPublicGood: Bool
    ) async throws -> [String: SigstoreVerifier] {
        let file = Shell.resolve(path)
        try await Shell.authorize(file)
        let data: Data
        do {
            data = try Data(contentsOf: file)
        } catch {
            throw AttestationError("unable to read file \(path): open \(path): \(GoPath.openError(file.path))")
        }
        var verifiers: [String: SigstoreVerifier] = [:]
        // `bufio.Reader.ReadBytes('\n')` loop: a last line without a
        // newline is never read.
        var lines = data.split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: false)
        if !lines.isEmpty { lines.removeLast() }
        for line in lines {
            let root: TrustedRoot
            do {
                root = try TrustedRoot(json: Data(line) + Data("\n".utf8))
            } catch {
                throw AttestationError("failed to create custom verifier: \(AttestationError.text(of: error))")
            }
            for authority in root.certificateAuthorities {
                let lowest = authority.intermediates.first ?? authority.root
                guard let issuer = lowest.issuerOrganizations.first else { continue }
                guard verifiers[issuer] == nil else { continue }
                switch issuer {
                case publicGoodIssuerOrg:
                    if noPublicGood {
                        throw AttestationError(
                            "detected public good instance but requested verification without public good instance")
                    }
                    verifiers[issuer] = try SigstoreVerifier(trustedRoot: root, configuration: .publicGood)
                case gitHubIssuerOrg:
                    verifiers[issuer] = try SigstoreVerifier(trustedRoot: root, configuration: .gitHub)
                default:
                    verifiers[issuer] = try SigstoreVerifier(trustedRoot: root, configuration: .custom(for: root))
                }
            }
        }
        return verifiers
    }

    /// `Verify`: every attestation that verifies against its issuer's
    /// trust root; when none does, the last error.
    func verify(_ attestations: [Attestation], policy: VerificationPolicy) async throws -> [Result] {
        guard !attestations.isEmpty else { throw AttestationError("no attestations were verified") }
        var results: [Result] = []
        var lastError: Error?
        for (index, attestation) in attestations.enumerated() {
            logger.verbosePrintf(
                "Verifying attestation \(index + 1)/\(attestations.count) against the configured Sigstore trust "
                    + "roots\n")
            do {
                results.append(try await verify(attestation, policy: policy))
            } catch {
                lastError = error
            }
        }
        if results.isEmpty, let lastError { throw lastError }
        return results
    }

    private func verify(_ attestation: Attestation, policy: VerificationPolicy) async throws -> Result {
        guard let bundle = attestation.bundle else {
            throw AttestationError("failed to get bundle issuer: unsupported bundle version: ")
        }
        let issuer: String
        do {
            issuer = try Self.bundleIssuer(bundle)
        } catch {
            throw AttestationError("failed to get bundle issuer: \(AttestationError.text(of: error))")
        }
        let verifier: SigstoreVerifier
        do {
            verifier = try chooseVerifier(issuer)
        } catch {
            throw AttestationError(
                "failed to choose verifier based on provided bundle issuer: \(AttestationError.text(of: error))")
        }
        logger.verbosePrintf("Attempting verification against issuer \"\(issuer)\"\n")
        do {
            let result = try await verifier.verify(bundle, policy: policy)
            logger.verbosePrint(logger.green("SUCCESS - attestation signature verified with \"\(issuer)\"\n"))
            return Result(attestation: attestation, verificationResult: result)
        } catch {
            logger.verbosePrint(logger.red("Failed to verify against issuer \"\(issuer)\" \n\n"))
            throw AttestationError("verifying with issuer \"\(issuer)\"")
        }
    }

    /// `getBundleIssuer`: the single organization of the leaf certificate's
    /// issuer, for v0.2+ bundles.
    static func bundleIssuer(_ bundle: SigstoreBundle) throws -> String {
        guard bundle.minVersion("0.2") else {
            throw AttestationError("unsupported bundle version: \(bundle.mediaType)")
        }
        guard let der = bundle.verificationMaterial?.leafCertificateBytes else {
            throw AttestationError("leaf cert not found")
        }
        let leaf: ParsedCertificate
        do {
            leaf = try ParsedCertificate(der: der)
        } catch {
            throw AttestationError("failed to get bundle verification content: validation error: \(error)")
        }
        let organizations = leaf.issuerOrganizations
        guard organizations.count == 1 else {
            throw AttestationError("expected the leaf certificate issuer to only have one organization")
        }
        return organizations[0]
    }

    private func chooseVerifier(_ issuer: String) throws -> SigstoreVerifier {
        if let custom {
            guard let verifier = custom[issuer] else {
                throw AttestationError("no custom verifier found for issuer \"\(issuer)\"")
            }
            return verifier
        }
        switch issuer {
        case Self.publicGoodIssuerOrg:
            if noPublicGood {
                throw AttestationError("detected public good instance but requested verification without public good "
                    + "instance")
            }
            guard let publicGood else {
                throw AttestationError("public good verifier is not available (initialization may have failed)")
            }
            return publicGood
        case Self.gitHubIssuerOrg:
            guard let gitHub else {
                throw AttestationError("GitHub verifier is not available (initialization may have failed)")
            }
            return gitHub
        default:
            throw AttestationError("leaf certificate issuer is not recognized")
        }
    }
}
