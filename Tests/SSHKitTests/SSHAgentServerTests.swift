#if os(macOS) || os(Linux)
@preconcurrency import Crypto
import Foundation
import SwiftPortsTestSupport
import Testing
@testable import SSHKit

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

@Suite("ssh-agent server over SSHExternalIdentity keys")
struct SSHAgentServerTests {
    private let key = P256.Signing.PrivateKey()
    private var identity: InMemorySSHExternalIdentity { InMemorySSHExternalIdentity(key: key, comment: "agent@test") }
    private var identities: SSHAgentServer.Identities {
        let identity = identity
        return { [identity] }
    }

    /// A not-yet-existing socket directory short enough for `sun_path` (104 bytes on Darwin).
    private func socketPath() -> String {
        let name = "a-" + UUID().uuidString.prefix(8)
        let root = TestTemporaryDirectory.root.appendingPathComponent(name).path
        return (root.utf8.count < 96 ? root : "/tmp/" + name) + "/s"
    }

    private func signRequest(_ data: [UInt8], blob: Data? = nil, flags: Int = 0) -> [UInt8] {
        [13] + AgentSocketClient.string(blob ?? SSHPublicKey(p256: key.publicKey).blob)
            + AgentSocketClient.string(data) + AgentSocketClient.uint32(flags)
    }

    /// `SSH_AGENT_SIGN_RESPONSE`'s signature checked with CryptoKit, not with SSHKit's verifier.
    private func verifyWithCryptoKit(_ reply: [UInt8], data: [UInt8]) throws -> Bool {
        var response = SSHWireReader(Array(reply.dropFirst()))
        #expect(reply.first == 14)
        var blob = SSHWireReader(try response.readString())
        #expect(try blob.readUTF8String() == "ecdsa-sha2-nistp256")
        var integers = SSHWireReader(try blob.readString())
        let r = try integers.readMPIntMagnitude(), s = try integers.readMPIntMagnitude()
        let raw = [UInt8](repeating: 0, count: 32 - r.count) + r + [UInt8](repeating: 0, count: 32 - s.count) + s
        return key.publicKey.isValidSignature(try P256.Signing.ECDSASignature(rawRepresentation: raw), for: Data(data))
    }

    @Test func requestIdentitiesListsKeysAndComments() async throws {
        let reply = await SSHAgentResponder(identities: identities).reply(to: [11])
        var writer = SSHWireWriter(bytes: [12])
        writer.uint32(1)
        writer.string(SSHPublicKey(p256: key.publicKey).blob)
        writer.string("agent@test")
        #expect(reply == writer.bytes)
    }

    @Test func signRequestVerifiesWithCryptoKit() async throws {
        let data = Array("session-id and userauth request".utf8)
        let responder = SSHAgentResponder(identities: identities)
        #expect(try verifyWithCryptoKit(await responder.reply(to: signRequest(data)), data: data))
        // `SSH_AGENT_RSA_SHA2_256` is ignored for an ECDSA key, as `agent_decode_alg` does.
        #expect(try verifyWithCryptoKit(await responder.reply(to: signRequest(data, flags: 2)), data: data))
    }

    @Test func derSignaturesFromAnIdentityAreReencoded() async throws {
        struct DERIdentity: SSHExternalIdentity {
            let key: P256.Signing.PrivateKey
            var publicKey: P256.Signing.PublicKey { key.publicKey }
            var comment: String { "" }
            func sign(_ data: Data) async throws -> SSHExternalSignature {
                .der(try key.signature(for: data).derRepresentation)
            }
        }
        let data = Array("payload".utf8)
        let identity = DERIdentity(key: key)
        let reply = await SSHAgentResponder(identities: { [identity] }).reply(to: signRequest(data))
        #expect(try verifyWithCryptoKit(reply, data: data))
    }

    @Test func everythingElseIsAFailure() async throws {
        let responder = SSHAgentResponder(identities: identities)
        let other = SSHPublicKey(p256: P256.Signing.PrivateKey().publicKey).blob
        // Unknown key, truncated request, add / remove / remove-all / lock / extension / unknown.
        let requests: [[UInt8]] = [
            signRequest([1], blob: other), [13, 0, 0], [17], [18], [19], [22], [27], [200]
        ]
        for request in requests {
            #expect(await responder.reply(to: request) == [5])
        }
    }

    @Test func signRequestsAreReportedWithThePeerPIDButNotTheData() async throws {
        let log = SignatureLog()
        let responder = SSHAgentResponder(identities: identities, onSignature: { await log.append($0) })
        let data = Array("payload".utf8)
        #expect(try verifyWithCryptoKit(await responder.reply(to: signRequest(data), peerPID: 4242), data: data))
        // A platform that can't tell the pid passes nil, and the signature still works.
        #expect(try verifyWithCryptoKit(await responder.reply(to: signRequest(data), peerPID: nil), data: data))
        // SSHKit doesn't read RSA keys, but a request for one is refused and reported like any
        // other. The key is from `ssh-keygen -t rsa -b 1024`, its fingerprint from `ssh-keygen -l`.
        let rsa = try #require(Data(base64Encoded:
            "AAAAB3NzaC1yc2EAAAADAQABAAAAgQDnKXOfliULfj+RUQYcf1JMouMfUv1d16BwcNlJ/5ptdy2QYcQZ"
            + "v+fww94G4FpklsDEjZ64+fT+7u9xDaw9HEo3lbQgA9TwA7YoI9lcwJ/+3fWoh5svRihPK9tipIDXYbKQ"
            + "3Jcd1vzP6W9ABHcV09nbvPhtlvCG1Z7l8q4clrVp+w=="))
        #expect(await responder.reply(to: signRequest(data, blob: rsa), peerPID: 7) == [5])
        // Neither a listing nor a request that is cut short is reported.
        _ = await responder.reply(to: [11], peerPID: 4242)
        _ = await responder.reply(to: [13, 0, 0], peerPID: 4242)
        let requests = await log.requests
        #expect(requests.map(\.peerPID) == [4242, nil, 7])
        let ours = SSHPublicKey(p256: key.publicKey).sha256Fingerprint
        #expect(requests.map(\.fingerprint) == [ours, ours, "SHA256:N3QnsuLGSvNxF7Vq7tczCU/8qughlKWtA5dRMaPnFjc"])
        #expect(requests.map(\.result) == [.signed, .signed, .refused])
        // The key, the client and the outcome: never the data that was signed.
        let fields = Mirror(reflecting: try #require(requests.first)).children.map(\.label)
        #expect(fields == ["fingerprint", "peerPID", "result"])
    }

    @Test func peerUIDPolicyMatchesSSHAgent() {
        #expect(SSHAgentPeerCredentials.permits(peerUID: 501, agentUID: 501))
        #expect(SSHAgentPeerCredentials.permits(peerUID: 0, agentUID: 501))
        #expect(!SSHAgentPeerCredentials.permits(peerUID: 502, agentUID: 501))
    }

    @Test func socketHygiene() async throws {
        let path = socketPath()
        let directory = (path as NSString).deletingLastPathComponent
        // A stale socket left by an earlier agent is replaced.
        try FileManager.default.createDirectory(
            atPath: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try AgentSocketClient.bindStaleSocket(path: path)
        let server = try await SSHAgentServer.start(socketPath: path, identities: identities)
        let socketMode = try #require(FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? Int)
        let directoryMode = try #require(
            FileManager.default.attributesOfItem(atPath: directory)[.posixPermissions] as? Int)
        #expect(socketMode == 0o600)
        #expect(directoryMode == 0o700)
        let client = try AgentSocketClient(path: path)
        client.request([11])
        #expect(client.reply()?.first == 12)
        await server.stop()
        #expect(!FileManager.default.fileExists(atPath: path))
        #expect(FileManager.default.fileExists(atPath: directory)) // not ours to remove
        #expect(client.isClosedByAgent())
        try? FileManager.default.removeItem(atPath: directory)
    }

    @Test func refusesAnOpenSocketDirectory() async throws {
        let directory = (socketPath() as NSString).deletingLastPathComponent
        try FileManager.default.createDirectory(
            atPath: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
        defer { try? FileManager.default.removeItem(atPath: directory) }
        await #expect(throws: SSHAgentError.insecureSocketDirectory(directory)) {
            try await SSHAgentServer.start(socketPath: directory + "/s", identities: identities)
        }
    }

    @Test(arguments: [
        // One byte over AGENT_MAX_LEN, and an empty message (no type byte) followed by more data.
        AgentSocketClient.uint32(256 * 1024 + 1) + [11],
        AgentSocketClient.uint32(0) + [0]
    ])
    func malformedFramingClosesTheConnection(_ bytes: [UInt8]) async throws {
        let path = socketPath()
        let server = try await SSHAgentServer.start(socketPath: path, identities: identities)
        let client = try AgentSocketClient(path: path)
        client.send(bytes)
        #expect(client.isClosedByAgent())
        // The agent keeps serving others.
        let other = try AgentSocketClient(path: path)
        other.request([11])
        #expect(other.reply()?.first == 12)
        await server.stop()
    }

    @Test func largestMessageIsAnswered() async throws {
        let path = socketPath()
        let server = try await SSHAgentServer.start(socketPath: path, identities: identities)
        let client = try AgentSocketClient(path: path)
        let data = [UInt8](repeating: 7, count: 256 * 1024 - 1 - 4 - 4 - 4 - 104)
        let request = signRequest(data)
        #expect(request.count <= 256 * 1024)
        client.request(request)
        #expect(try verifyWithCryptoKit(try #require(client.reply()), data: data))
        await server.stop()
    }

    @Test(.enabled(if: getuid() != 0, "root may always connect, as in ssh-agent"))
    func wrongUIDIsRefused() async throws {
        let path = socketPath()
        let server = try await SSHAgentServer.start(
            socketPath: path, idleTimeout: .seconds(30), agentUID: getuid() + 1, identities: identities)
        let client = try AgentSocketClient(path: path)
        client.request([11])
        #expect(client.reply() == nil)
        await server.stop()
    }

    @Test func idleConnectionTimesOut() async throws {
        let path = socketPath()
        let server = try await SSHAgentServer.start(
            socketPath: path, idleTimeout: .milliseconds(200), identities: identities)
        let client = try AgentSocketClient(path: path)
        client.request([11])
        #expect(client.reply()?.first == 12)
        client.send([0, 0]) // half a header, never completed
        #expect(client.isClosedByAgent())
        await server.stop()
    }

    @Test func sshsigOverAnExternalIdentityVerifies() async throws {
        let message = Data("signed commit\n".utf8)
        let signature = try await SSHSignature(
            signing: message, namespace: "git", identity: identity)
        try SSHSignature(armored: signature.armored).verify(message: message, namespace: "git")
    }
}
#endif
