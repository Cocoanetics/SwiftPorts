#if os(macOS) || os(Linux)
@preconcurrency import Crypto
import Foundation
import SSHTestSupport
import SwiftPortsTestSupport
import Testing
@testable import SSHKit

/// The agent and its SSHSIG against the real OpenSSH tools: `ssh-add`, `ssh-keygen -Y` and `ssh`.
@Suite("ssh-agent server against system OpenSSH",
       .enabled(if: FileManager.default.isExecutableFile(atPath: "/usr/bin/ssh-add")
                && FileManager.default.isExecutableFile(atPath: "/usr/bin/ssh-keygen")))
struct SSHAgentOpenSSHTests {
    private let key = P256.Signing.PrivateKey()
    private var identity: InMemorySSHExternalIdentity { InMemorySSHExternalIdentity(key: key, comment: "agent@test") }
    private var identities: SSHAgentServer.Identities {
        let identity = identity
        return { [identity] }
    }
    private var publicLine: String { SSHPublicKey(p256: key.publicKey).openSSHLine(comment: "agent@test") }

    private func directory() throws -> URL {
        let root = TestTemporaryDirectory.root.appendingPathComponent("agent-openssh-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    private func socketPath() -> String {
        let name = "o-" + UUID().uuidString.prefix(8)
        let root = TestTemporaryDirectory.root.appendingPathComponent(name).path
        return (root.utf8.count < 96 ? root : "/tmp/" + name) + "/s"
    }

    @discardableResult
    private func system(_ executable: String, _ argv: [String], agent: String?, in root: URL,
                        input: Data = Data()) throws -> (code: Int32, out: String, err: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = argv
        process.currentDirectoryURL = root
        var environment = ["PATH": "/usr/bin:/bin", "HOME": root.path]
        environment["SSH_AUTH_SOCK"] = agent
        process.environment = environment
        let stdin = Pipe(), stdout = Pipe(), stderr = Pipe()
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = stderr
        try process.run()
        stdin.fileHandleForWriting.write(input)
        try stdin.fileHandleForWriting.close()
        let out = stdout.fileHandleForReading.readDataToEndOfFile()
        let err = stderr.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: out, as: UTF8.self), String(decoding: err, as: UTF8.self))
    }

    @Test func sshAddListsTheKey() async throws {
        let root = try directory()
        let path = socketPath()
        let server = try await SSHAgentServer.start(socketPath: path, identities: identities)
        let listed = try system("/usr/bin/ssh-add", ["-L"], agent: path, in: root)
        await server.stop()
        #expect(listed.code == 0)
        #expect(listed.out == publicLine + "\n")
    }

    @Test func sshKeygenSignsWithTheAgentAndVerifies() async throws {
        let root = try directory()
        let path = socketPath()
        let server = try await SSHAgentServer.start(socketPath: path, identities: identities)
        try (publicLine + "\n").write(to: root.appendingPathComponent("key.pub"), atomically: true, encoding: .utf8)
        try ("alice " + publicLine + "\n")
            .write(to: root.appendingPathComponent("allowed"), atomically: true, encoding: .utf8)
        let message = Data("signed through the agent\n".utf8)
        try message.write(to: root.appendingPathComponent("message"))
        let signed = try system("/usr/bin/ssh-keygen", ["-Y", "sign", "-f", "key.pub", "-n", "git", "message"],
                                agent: path, in: root)
        await server.stop()
        #expect(signed.code == 0, "\(signed.err)")
        let verified = try system(
            "/usr/bin/ssh-keygen", ["-Y", "verify", "-f", "allowed", "-I", "alice", "-n", "git", "-s", "message.sig"],
            agent: nil, in: root, input: message)
        #expect(verified.code == 0, "\(verified.err)")
        // And SSHKit reads what OpenSSH wrote through the agent.
        let armored = try String(contentsOf: root.appendingPathComponent("message.sig"), encoding: .utf8)
        try SSHSignature(armored: armored).verify(message: message, namespace: "git")
    }

    @Test func sshsigFromAnExternalIdentityVerifiesWithSSHKeygen() async throws {
        let root = try directory()
        try ("alice " + publicLine + "\n")
            .write(to: root.appendingPathComponent("allowed"), atomically: true, encoding: .utf8)
        let message = Data("tree 4b825dc642cb6eb9a060e54bf8d69288fbee4904\n".utf8)
        let signature = try await SSHSignature(
            signing: message, namespace: "git", identity: identity)
        try signature.armored.write(to: root.appendingPathComponent("message.sig"), atomically: true, encoding: .utf8)
        let verified = try system(
            "/usr/bin/ssh-keygen", ["-Y", "verify", "-f", "allowed", "-I", "alice", "-n", "git", "-s", "message.sig"],
            agent: nil, in: root, input: message)
        #expect(verified.code == 0, "\(verified.err)")
        #expect(verified.out.hasPrefix("Good \"git\" signature for alice with ECDSA key"))
        let wrongNamespace = try system(
            "/usr/bin/ssh-keygen", ["-Y", "verify", "-f", "allowed", "-I", "alice", "-n", "file", "-s", "message.sig"],
            agent: nil, in: root, input: message)
        #expect(wrongNamespace.code != 0)
    }

    @Test(.enabled(if: FileManager.default.isExecutableFile(atPath: "/usr/bin/ssh")))
    func sshAuthenticatesThroughTheAgent() async throws {
        let root = try directory()
        let publicKeyPath = root.appendingPathComponent("key.pub")
        try (publicLine + "\n").write(to: publicKeyPath, atomically: true, encoding: .utf8)
        guard let sshd = try await ThrowawaySSHD.start(authorizingPublicKeyPath: publicKeyPath.path) else { return }
        defer { sshd.stop() }
        let knownHosts = root.appendingPathComponent("known_hosts")
        try (sshd.knownHostsLine() + "\n").write(to: knownHosts, atomically: true, encoding: .utf8)
        let path = socketPath()
        let server = try await SSHAgentServer.start(socketPath: path, identities: identities)
        let user = ProcessInfo.processInfo.environment["USER"] ?? NSUserName()
        let session = try system("/usr/bin/ssh", [
            "-F", "/dev/null", "-o", "BatchMode=yes", "-o", "IdentityAgent=\(path)",
            "-o", "UserKnownHostsFile=\(knownHosts.path)", "-o", "StrictHostKeyChecking=yes",
            "-p", String(sshd.port), "\(user)@127.0.0.1", "echo agent-auth"
        ], agent: nil, in: root)
        await server.stop()
        #expect(session.code == 0, "\(session.err)")
        #expect(session.out == "agent-auth\n")
    }
}
#endif
