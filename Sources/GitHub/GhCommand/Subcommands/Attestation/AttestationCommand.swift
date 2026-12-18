import ArgumentParser

/// `gh attestation` (alias `at`): download and verify artifact
/// attestations, and print the Sigstore trusted roots they are checked
/// against.
struct AttestationCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "attestation",
        abstract: "Work with artifact attestations",
        discussion: "Download and verify artifact attestations.",
        subcommands: [
            AttestationDownload.self,
            AttestationVerify.self,
            AttestationTrustedRoot.self
        ],
        aliases: ["at"]
    )
}
