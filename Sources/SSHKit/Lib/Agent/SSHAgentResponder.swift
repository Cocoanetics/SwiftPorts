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

    let keySource: any SSHAgentKeySource

    func reply(to request: [UInt8]) async -> [UInt8] {
        var reader = SSHWireReader(Array(request.dropFirst()))
        switch request.first {
        case Self.requestIdentities: return await identities()
        case Self.signRequest: return await sign(&reader)
        default: return [Self.failure]
        }
    }

    /// `process_request_identities`: uint32 nkeys, then string key blob and string comment each.
    private func identities() async -> [UInt8] {
        guard let identities = try? await keySource.identities() else { return [Self.failure] }
        var writer = SSHWireWriter(bytes: [Self.identitiesAnswer])
        writer.uint32(UInt32(identities.count))
        for identity in identities {
            writer.string(identity.publicKey.blob)
            writer.string(identity.comment)
        }
        return writer.bytes
    }

    /// `process_sign_request2`: string key blob, string data, uint32 flags. A malformed request,
    /// a key the source doesn't list, or a failed signature answers `SSH_AGENT_FAILURE`; the
    /// signed data is never logged.
    private func sign(_ reader: inout SSHWireReader) async -> [UInt8] {
        guard let blob = try? reader.readString(),
              let key = try? SSHPublicKey(blob: Data(blob)),
              let data = try? reader.readString(),
              let flags = try? reader.readUInt32(),
              let identity = try? await keySource.identities().first(where: { $0.publicKey == key }),
              let signature = try? await keySource.sign(Data(data), with: identity, flags: flags).blob()
        else {
            return [Self.failure]
        }
        var writer = SSHWireWriter(bytes: [Self.signResponse])
        writer.string(signature)
        return writer.bytes
    }
}
