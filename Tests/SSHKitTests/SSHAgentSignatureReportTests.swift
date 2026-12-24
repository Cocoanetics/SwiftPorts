#if os(macOS) || os(Linux)
@preconcurrency import Crypto
import Foundation
import SwiftPortsTestSupport
import Testing
@testable import SSHKit

/// `onSignature` against clients in other processes, each an `ssh-add -T` (#358).
@Suite("ssh-agent server reports which process asked for each signature",
       .enabled(if: FileManager.default.isExecutableFile(atPath: "/usr/bin/ssh-add")), .timeLimit(.minutes(1)))
struct SSHAgentSignatureReportTests {
    /// Signs once every signature `gate` counts has been asked for.
    private struct GatedIdentity: SSHExternalIdentity {
        let key: P256.Signing.PrivateKey
        let gate: SignatureGate
        var publicKey: P256.Signing.PublicKey { key.publicKey }
        var comment: String { "" }

        func sign(_ data: Data) async throws -> SSHExternalSignature {
            await gate.arrive()
            return .raw(try key.signature(for: data).rawRepresentation)
        }
    }

    /// Listed, but never signs, as when the host's Keychain prompt is declined.
    private struct DecliningIdentity: SSHExternalIdentity {
        let publicKey: P256.Signing.PublicKey
        var comment: String { "" }

        func sign(_ data: Data) async throws -> SSHExternalSignature {
            throw CancellationError()
        }
    }

    private func directory() throws -> URL {
        let root = TestTemporaryDirectory.root.appendingPathComponent("agent-pid-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    /// A not-yet-existing socket directory short enough for `sun_path` (104 bytes on Darwin).
    private func socketPath() -> String {
        let name = "p-" + UUID().uuidString.prefix(8)
        let root = TestTemporaryDirectory.root.appendingPathComponent(name).path
        return (root.utf8.count < 96 ? root : "/tmp/" + name) + "/s"
    }

    private func publicKeyFile(_ key: P256.Signing.PublicKey, in root: URL) throws -> URL {
        let file = root.appendingPathComponent("\(UUID().uuidString.prefix(8)).pub")
        try (SSHPublicKey(p256: key).openSSHLine() + "\n").write(to: file, atomically: true, encoding: .utf8)
        return file
    }

    private func fingerprint(_ key: P256.Signing.PublicKey) -> String {
        SSHPublicKey(p256: key).sha256Fingerprint
    }

    @Test func reportsTheProcessThatAsked() async throws {
        let root = try directory()
        let key = P256.Signing.PrivateKey()
        let identity = InMemorySSHExternalIdentity(key: key)
        let log = SignatureLog()
        let server = try await SSHAgentServer.start(
            socketPath: socketPath(), identities: { [identity] }, onSignature: { await log.append($0) })
        let client = try SSHAddKeyTest(publicKeyFile: publicKeyFile(key.publicKey, in: root), agent: server.socketPath)
        let status = await client.exitStatus()
        await server.stop()
        #expect(status == 0, "\(client.errors)")
        let requests = await log.requests
        #expect(requests.map(\.peerPID) == [client.pid])
        #expect(requests.map(\.fingerprint) == [fingerprint(key.publicKey)])
        #expect(requests.map(\.result) == [.signed])
    }

    @Test func concurrentClientsAreToldApart() async throws {
        let root = try directory()
        let keys = [P256.Signing.PrivateKey(), P256.Signing.PrivateKey()]
        // Neither key signs before both requests are in, so both clients are connected at once.
        let gate = SignatureGate(count: keys.count)
        let identities: [any SSHExternalIdentity] = keys.map { GatedIdentity(key: $0, gate: gate) }
        let log = SignatureLog()
        let server = try await SSHAgentServer.start(
            socketPath: socketPath(), identities: { identities }, onSignature: { await log.append($0) })
        let clients = try keys.map {
            try SSHAddKeyTest(publicKeyFile: publicKeyFile($0.publicKey, in: root), agent: server.socketPath)
        }
        var statuses: [Int32?] = []
        for client in clients {
            statuses.append(await client.exitStatus())
        }
        await server.stop()
        #expect(statuses == [0, 0], "\(clients.map(\.errors))")
        let requests = await log.requests
        #expect(requests.count == 2)
        for (client, key) in zip(clients, keys) {
            let reported = requests.filter { $0.fingerprint == fingerprint(key.publicKey) }
            #expect(reported.map(\.peerPID) == [client.pid])
        }
    }

    @Test func refusedRequestsAreReportedAsRefused() async throws {
        let root = try directory()
        // One key is listed but its identity declines to sign; the other isn't listed at all.
        let declining = DecliningIdentity(publicKey: P256.Signing.PrivateKey().publicKey)
        let unlisted = P256.Signing.PrivateKey().publicKey
        let log = SignatureLog()
        let server = try await SSHAgentServer.start(
            socketPath: socketPath(), identities: { [declining] }, onSignature: { await log.append($0) })
        var clients: [SSHAddKeyTest] = []
        var statuses: [Int32?] = []
        for key in [declining.publicKey, unlisted] {
            let client = try SSHAddKeyTest(publicKeyFile: publicKeyFile(key, in: root), agent: server.socketPath)
            statuses.append(await client.exitStatus())
            clients.append(client)
        }
        await server.stop()
        #expect(statuses == [1, 1], "\(clients.map(\.errors))")
        let requests = await log.requests
        #expect(requests.map(\.result) == [.refused, .refused])
        #expect(requests.map(\.peerPID) == clients.map { Optional($0.pid) })
        #expect(requests.map(\.fingerprint) == [fingerprint(declining.publicKey), fingerprint(unlisted)])
    }
}
#endif
