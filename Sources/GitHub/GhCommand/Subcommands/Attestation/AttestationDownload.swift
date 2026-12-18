import ArgumentParser
import Foundation
import ShellKit
import SigstoreKit

/// `gh attestation download <file-path> (--owner | --repo)`: save an
/// artifact's attestation bundles to `<algorithm>:<digest>.jsonl` in the
/// current directory, for `gh attestation verify --bundle`.
struct AttestationDownload: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "download",
        abstract: "Download an artifact's attestations for offline use",
        discussion: """
        Download attestations associated with an artifact for offline use.

        The command requires a file path or `oci://<image-uri>`, and either the
        `--repo` flag (e.g. --repo github/example) or the `--owner` flag
        (e.g. --owner github).

        Any associated bundle(s) will be written to a file in the current
        directory named after the artifact's digest. For example, if the
        digest is "sha256:1234", the file will be named "sha256:1234.jsonl".
        On Windows, where colons can't be used in file names, a dash
        separates the algorithm from the digest ("sha256-1234.jsonl").

        Authenticate with the container registry before providing an OCI URI.
        """
    )

    @Argument(help: "Path to the artifact file or oci://<image-uri>.")
    var artifacts: [String] = []

    @Option(name: [.customShort("o"), .long], help: "GitHub organization to scope attestation lookup by")
    var owner: String?

    @Option(name: [.customShort("R"), .long], help: "Repository name in the format <owner>/<repo>")
    var repo: String?

    @Option(name: .customLong("predicate-type"), help: "Filter attestations by provided predicate type")
    var predicateType: String = ""

    @Option(name: [.customShort("d"), .customLong("digest-alg")],
            help: "The algorithm used to compute a digest of the artifact: {sha256|sha512}")
    var digestAlgorithm: String = "sha256"

    @Option(name: [.customShort("L"), .long], help: "Maximum number of attestations to fetch")
    var limit: Int = AttestationAPIClient.defaultLimit

    @Option(name: .long, help: "Configure host to use")
    var hostname: String?

    func run() async throws {
        let logger = AttestationLogger.live()
        if let status = try await execute(
            logger: logger,
            apiClient: { try await AttestationAPIClient.live(logger: logger, host: hostname) },
            directory: Shell.currentDirectory
        ) {
            throw status
        }
    }

    /// Upstream's flag checks, auth and `runDownload`, with the API client,
    /// output directory and digesting injectable. Returns the exit code to
    /// throw, or nil on success.
    func execute(
        logger: AttestationLogger,
        apiClient: () async throws -> AttestationAPIClient,
        directory: URL,
        digest: ((String, String) async throws -> DigestedArtifact)? = nil,
        registry: OCIRegistryClient = OCIRegistryClient()
    ) async throws -> ExitCode? {
        func fail(_ message: String) -> ExitCode {
            logger.error(message + "\n")
            return ExitCode(1)
        }
        guard ["sha256", "sha512"].contains(digestAlgorithm) else {
            return fail("invalid argument \"\(digestAlgorithm)\" for \"-d, --digest-alg\" flag: valid values are "
                + "{sha256|sha512}")
        }
        if artifacts.count > 1 { return fail("too many arguments") }
        guard let artifactPath = artifacts.first else {
            return fail("must specify file path or container image URI, as well as one of --owner or --repo")
        }
        let client = try await apiClient()
        if owner != nil, repo != nil {
            return fail("if any flags in the group [owner repo] are set none of the others can be; [owner repo] were "
                + "all set")
        }
        if owner == nil, repo == nil {
            return fail("at least one of the flags in the group [owner repo] is required")
        }
        guard (1...1000).contains(limit) else {
            return fail("limit \(limit) not allowed, must be between 1 and 1000")
        }
        let host = hostname ?? Shell.env("GH_HOST").flatMap { $0.isEmpty ? nil : $0 } ?? "github.com"
        if let unsupported = AttestationHost.unsupportedReason(host) {
            return fail(unsupported)
        }
        do {
            try await download(
                artifactPath: artifactPath, client: client, logger: logger, directory: directory,
                digest: digest ?? { try await DigestedArtifact.digest($0, algorithm: $1, registry: registry) })
            return nil
        } catch {
            return fail("Failed to download the artifact's bundle(s): \(AttestationError.text(of: error))")
        }
    }

    /// `runDownload`.
    private func download(
        artifactPath: String,
        client: AttestationAPIClient,
        logger: AttestationLogger,
        directory: URL,
        digest: (String, String) async throws -> DigestedArtifact
    ) async throws {
        let artifact: DigestedArtifact
        do {
            artifact = try await digest(artifactPath, digestAlgorithm)
        } catch {
            throw AttestationError("failed to digest artifact: \(AttestationError.text(of: error))")
        }
        logger.verbosePrintf("Downloading trusted metadata for artifact \(artifactPath)\n\n")
        var params = AttestationAPIClient.FetchParams(digest: artifact.digestWithAlgorithm, limit: limit)
        params.owner = owner ?? ""
        params.repo = repo ?? ""
        var attestations: [Attestation]
        do {
            attestations = try await client.attestations(params)
        } catch let error as AttestationError where error == .noAttestationsFound {
            logger.out("No attestations found for \(artifactPath)\n")
            return
        } catch {
            throw AttestationError("failed to fetch attestations: \(AttestationError.text(of: error))")
        }
        if !predicateType.isEmpty {
            do {
                attestations = try Attestation.filter(attestations, predicateType: predicateType)
            } catch {
                throw AttestationError("failed to filter attestations: \(AttestationError.text(of: error))")
            }
        }
        let path = try await Self.writeMetadataFile(
            attestations, digest: artifact.digestWithAlgorithm, directory: directory)
        logger.out("Wrote attestations to file \(path).\nAny previous content has been overwritten\n\n")
        logger.out(logger.green("The trusted metadata is now available at \(path)\n"))
    }

    /// `LiveStore.createMetadataFile`: one bundle per line, as
    /// `json.Marshal` writes it, replacing any earlier file.
    static func writeMetadataFile(
        _ attestations: [Attestation], digest: String, directory: URL
    ) async throws -> String {
        #if os(Windows)
        let name = digest.replacingOccurrences(of: ":", with: "-") + ".jsonl"
        #else
        let name = digest + ".jsonl"
        #endif
        let lines = attestations.map { JSONText.htmlEscaped($0.bundle?.protoJSON() ?? "null") + "\n" }.joined()
        let file = directory.appendingPathComponent(name)
        do {
            try await Shell.authorize(file)
            try Data(lines.utf8).write(to: file)
        } catch {
            throw AttestationError(
                "failed to write attestation: failed to write attestations to file\nfailed to create file: "
                    + "\(error.localizedDescription)")
        }
        return name
    }
}
