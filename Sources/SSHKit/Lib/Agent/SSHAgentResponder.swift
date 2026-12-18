#if !os(Windows)
import Foundation

/// `ssh-agent.c`'s `process_message` for a read-only agent: answers one request body (the type
/// byte and its contents, without the length prefix) with one reply body. Only
/// `SSH_AGENTC_REQUEST_IDENTITIES` and `SSH_AGENTC_SIGN_REQUEST` succeed; every other type,
/// adding and removing keys, locking and extensions included, gets `SSH_AGENT_FAILURE`, which
/// is also what `ssh-agent` sends for an unknown message.
struct SSHAgentResponder: Sendable {
    static let failure: UInt8 = 5
    static let requestIdentities: UInt8 = 11
    static let identitiesAnswer: UInt8 = 12
    static let signRequest: UInt8 = 13
    static let signResponse: UInt8 = 14

    let identities: SSHAgentServer.Identities

    func reply(to request: [UInt8]) async -> [UInt8] {
        var reader = SSHWireReader(Array(request.dropFirst()))
        switch request.first {
        case Self.requestIdentities: return await identitiesAnswer()
        case Self.signRequest: return await sign(&reader)
        default: return [Self.failure]
        }
    }

    /// `process_request_identities`: uint32 nkeys, then string key blob and string comment each.
    private func identitiesAnswer() async -> [UInt8] {
        guard let identities = try? await identities() else { return [Self.failure] }
        var writer = SSHWireWriter(bytes: [Self.identitiesAnswer])
        writer.uint32(UInt32(identities.count))
        for identity in identities {
            writer.string(identity.sshPublicKey.blob)
            writer.string(identity.comment)
        }
        return writer.bytes
    }

    /// `process_sign_request2`: string key blob, string data, uint32 flags. A malformed request,
    /// a key not listed, or a failed signature answers `SSH_AGENT_FAILURE`; the signed data is
    /// never logged. The `SSH_AGENT_RSA_SHA2_*` flags only pick RSA algorithms
    /// (`agent_decode_alg`), so an ECDSA key ignores them.
    private func sign(_ reader: inout SSHWireReader) async -> [UInt8] {
        guard let blob = try? reader.readString(),
              let key = try? SSHPublicKey(blob: Data(blob)),
              let data = try? reader.readString(),
              (try? reader.readUInt32()) != nil,
              let identity = try? await identities().first(where: { $0.sshPublicKey == key }),
              let signature = try? await identity.sign(Data(data)).blob()
        else {
            return [Self.failure]
        }
        var writer = SSHWireWriter(bytes: [Self.signResponse])
        writer.string(signature)
        return writer.bytes
    }
}
#endif
