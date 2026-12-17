import ArgumentParser
import Foundation
import ShellKit
import SigstoreKit

/// `gh attestation trusted-root`: refresh the Sigstore trusted roots
/// through TUF and print them as JSON lines, the `--custom-trusted-root`
/// input for offline verification.
struct AttestationTrustedRoot: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "trusted-root",
        abstract: "Output trusted_root.jsonl contents, likely for offline verification",
        discussion: """
        Output contents for a trusted_root.jsonl file, likely for offline verification.

        When using `gh attestation verify`, if your machine is on the internet,
        this will happen automatically. But to do offline verification, you need to
        supply a trusted root file with `--custom-trusted-root`; this command
        will help you fetch a `trusted_root.jsonl` file for that purpose.

        You can call this command without any flags to get a trusted root file covering
        the Sigstore Public Good Instance as well as GitHub's Sigstore instance.

        Otherwise you can use `--tuf-url` to specify the URL of a custom TUF
        repository mirror, and `--tuf-root` should be the path to the
        `root.json` file that you securely obtained out-of-band.

        If you just want to verify the integrity of your local TUF repository, and don't
        want the contents of a trusted_root.jsonl file, use `--verify-only`.
        """
    )

    @Argument(help: .hidden)
    var arguments: [String] = []

    @Option(name: .customLong("tuf-url"), help: "URL to the TUF repository mirror")
    var tufURL: String?

    @Option(name: .customLong("tuf-root"), help: "Path to the TUF root.json file on disk")
    var tufRoot: String?

    @Flag(name: .customLong("verify-only"), help: "Don't output trusted_root.jsonl contents")
    var verifyOnly = false

    @Option(name: .long, help: "Configure host to use")
    var hostname: String?

    func run() async throws {
        if let status = await execute(logger: .live()) { throw status }
    }

    /// Upstream's checks and `getTrustedRoot`, with TUF access injectable.
    /// Returns the exit code to throw, or nil on success.
    func execute(
        logger: AttestationLogger,
        client: (TUFClient.Options) async throws -> TUFClient = { try await TUFClient.load(options: $0) }
    ) async -> ExitCode? {
        func fail(_ message: String) -> ExitCode {
            logger.error(message + "\n")
            return ExitCode(1)
        }
        if !arguments.isEmpty {
            return fail("accepts 0 arg(s), received \(arguments.count)")
        }
        if (tufURL == nil) != (tufRoot == nil) {
            return fail("if any flags in the group [tuf-url tuf-root] are set they must all be set; missing "
                + "[\(tufURL == nil ? "tuf-url" : "tuf-root")]")
        }
        let host = hostname ?? Shell.env("GH_HOST").flatMap { $0.isEmpty ? nil : $0 } ?? "github.com"
        if let unsupported = AttestationHost.unsupportedReason(host) {
            return fail(unsupported)
        }

        // (repository, root.json override) pairs; the target is always
        // `trusted_root.json`.
        var sources: [(TUFRepository, Data?)] = []
        if let tufURL, let tufRoot {
            let path = Shell.resolve(tufRoot)
            do {
                try await Shell.authorize(path)
                sources.append((TUFRepository(baseURL: tufURL), try Data(contentsOf: path)))
            } catch {
                return fail("Failed to verify the TUF repository: failed to read root file \(tufRoot): open "
                    + "\(tufRoot): \(GoPath.openError(path.path))")
            }
        } else {
            sources = [(.publicGood, nil), (.gitHub, nil)]
        }

        for (repository, root) in sources {
            let tuf: TUFClient
            do {
                tuf = try await client(TUFTrustedRootSource.options(repository, cacheValidity: 0, root: root))
            } catch {
                return fail("Failed to verify the TUF repository: failed to create TUF client: "
                    + "\(AttestationError.text(of: error))")
            }
            let target: Data
            do {
                target = try JSONCompact.compact(try await tuf.target("trusted_root.json"))
            } catch {
                return fail("Failed to verify the TUF repository: failed to retrieve trusted root trusted_root.json "
                    + "via TUF: \(AttestationError.text(of: error))")
            }
            if verifyOnly {
                logger.out("Local TUF repository for \(repository.baseURL) updated and verified\n")
            } else {
                logger.out(String(decoding: target, as: UTF8.self) + "\n")
            }
        }
        return nil
    }
}
