#if os(macOS) || os(Linux)
@preconcurrency import Crypto
import Foundation
import SSHTestSupport
import SwiftPortsTestSupport
import Testing
@testable import SSHKit

/// Caller-supplied identities (issue #349) logging in to a real, throwaway OpenSSH `sshd`, in the
/// order and under the `IdentitiesOnly` rule `pubkey_prepare` gives agent keys.
@Suite("SSHClient supplied identities (throwaway sshd)")
struct SSHClientSuppliedIdentityTests {
    private let identity = SSHPrivateKey(p256Key: P256.Signing.PrivateKey(), comment: "supplied@test")

    private struct Fixture {
        let sshd: ThrowawaySSHD
        let root: URL
        let knownHostsPath: String
    }

    private func start() async throws -> Fixture? {
        let root = TestTemporaryDirectory.root.appendingPathComponent("supplied-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let authorized = root.appendingPathComponent("authorized.pub").path
        try (identity.publicKey.openSSHLine() + "\n").write(toFile: authorized, atomically: true, encoding: .utf8)
        guard let sshd = try await ThrowawaySSHD.start(authorizingPublicKeyPath: authorized) else { return nil }
        let knownHostsPath = root.appendingPathComponent("known_hosts").path
        try sshd.knownHostsLine().write(toFile: knownHostsPath, atomically: true, encoding: .utf8)
        return Fixture(sshd: sshd, root: root, knownHostsPath: knownHostsPath)
    }

    private func config(_ fixture: Fixture, identitiesOnly: Bool, identityFile: String) throws -> String {
        let path = fixture.root.appendingPathComponent("ssh_config-\(UUID().uuidString)").path
        try """
            Host supplied
                HostName 127.0.0.1
                Port \(fixture.sshd.port)
                User \(ProcessInfo.processInfo.environment["USER"] ?? NSUserName())
                IdentityFile "\(identityFile)"
                IdentitiesOnly \(identitiesOnly ? "yes" : "no")
                UserKnownHostsFile "\(fixture.knownHostsPath)"
                StrictHostKeyChecking yes
            """.write(toFile: path, atomically: true, encoding: .utf8)
        return path
    }

    private func echo(configPath: String) async throws -> String {
        let client = try await SSHClient.connect(host: "supplied", configPath: configPath) { host in
            host == "supplied" ? [identity] : []
        }
        do {
            let exec = try await client.exec("echo supplied")
            var stdout: [UInt8] = []
            for await chunk in exec.stdout { stdout.append(contentsOf: chunk) }
            #expect(try await exec.exitStatus == 0)
            try await client.close()
            return String(decoding: stdout, as: UTF8.self)
        } catch {
            try? await client.close()
            throw error
        }
    }

    @Test func suppliedIdentityLogsIn() async throws {
        guard let fixture = try await start() else { return }
        defer { fixture.sshd.stop() }
        let configPath = try config(
            fixture, identitiesOnly: false, identityFile: fixture.root.appendingPathComponent("absent").path)
        #expect(try await echo(configPath: configPath) == "supplied\n")
    }

    @Test func identitiesOnlyAdmitsAKeyAnIdentityFileNames() async throws {
        guard let fixture = try await start() else { return }
        defer { fixture.sshd.stop() }
        let identityFile = fixture.root.appendingPathComponent("id_ecdsa").path
        try (identity.publicKey.openSSHLine() + "\n")
            .write(toFile: identityFile + ".pub", atomically: true, encoding: .utf8)
        let configPath = try config(fixture, identitiesOnly: true, identityFile: identityFile)
        #expect(try await echo(configPath: configPath) == "supplied\n")
    }

    @Test func identitiesOnlyLeavesOutOtherKeys() async throws {
        guard let fixture = try await start() else { return }
        defer { fixture.sshd.stop() }
        let configPath = try config(
            fixture, identitiesOnly: true, identityFile: fixture.root.appendingPathComponent("absent").path)
        await #expect(throws: SSHError.self) { _ = try await echo(configPath: configPath) }
    }

    @Test func orderFollowsPubkeyPrepare() async throws {
        let root = TestTemporaryDirectory.root.appendingPathComponent("order-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let other = SSHPrivateKey(p256Key: P256.Signing.PrivateKey())
        let matched = root.appendingPathComponent("matched").path
        try identity.publicKey.openSSHLine().write(toFile: matched + ".pub", atomically: true, encoding: .utf8)
        let files = [root.appendingPathComponent("first").path, matched]
        let open = try await SSHIdentityOrder.prepare(
            identities: [other, identity], identityFiles: files, identitiesOnly: false)
        #expect(open.identities.map(\.publicKey) == [other.publicKey, identity.publicKey])
        #expect(open.identityFiles == [files[0]])
        let only = try await SSHIdentityOrder.prepare(
            identities: [other, identity], identityFiles: files, identitiesOnly: true)
        #expect(only.identities.map(\.publicKey) == [identity.publicKey])
        #expect(only.identityFiles == [files[0]])
    }
}
#endif
