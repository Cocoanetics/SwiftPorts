#if os(macOS) || os(Linux)
@preconcurrency import Crypto
import Foundation
import ShellKit
import SSHKit
import SSHTestSupport
import SwiftPortsTestSupport
import Testing
@testable import SSHCommand

@Suite("ssh executable with supplied identities (throwaway sshd)")
struct SSHExecutableSuppliedIdentityTests {
    @Test("a P-256 identity from identityProvider logs in")
    func suppliedIdentityLogsIn() async throws {
        let root = TestTemporaryDirectory.root.appendingPathComponent("ssh-supplied-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let identity = SSHPrivateKey(p256Key: P256.Signing.PrivateKey())
        let publicKeyPath = root.appendingPathComponent("id_ecdsa.pub").path
        try (identity.publicKey.openSSHLine() + "\n").write(toFile: publicKeyPath, atomically: true, encoding: .utf8)
        guard let sshd = try await ThrowawaySSHD.start(authorizingPublicKeyPath: publicKeyPath) else { return }
        defer { sshd.stop() }
        let knownHostsPath = root.appendingPathComponent("known_hosts").path
        try sshd.knownHostsLine().write(toFile: knownHostsPath, atomically: true, encoding: .utf8)
        let configPath = root.appendingPathComponent("ssh_config").path
        try sshd.writeSSHConfig(
            to: configPath, alias: "supplied", identityPath: root.appendingPathComponent("id_ecdsa").path,
            knownHostsPath: knownHostsPath)

        let stdout = OutputSink()
        let stderr = OutputSink()
        let provider: SSHIdentityProvider = { host in host == "supplied" ? [identity] : [] }
        let exit = await SSHExecutable.$identityProvider.withValue(provider) {
            await SSHExecutable.run(
                argv: ["-F", configPath, "supplied", "echo supplied-identity"],
                stdin: .empty, stdout: stdout, stderr: stderr)
        }
        stdout.finish()
        stderr.finish()
        let diagnostics = await stderr.readAllString()
        #expect(exit == 0, "\(diagnostics)")
        #expect(await stdout.readAllString() == "supplied-identity\n")
    }
}
#endif
