import Foundation

/// `io.intoto.Envelope`: a DSSE envelope.
public struct DSSEEnvelope: Sendable, Equatable {
    /// The in-toto media type gh's attestations carry.
    public static let inTotoPayloadType = "application/vnd.in-toto+json"

    public var payload: Data
    public var payloadType: String
    public var signatures: [Signature]

    public struct Signature: Sendable, Equatable {
        public var sig: Data
        public var keyid: String
    }

    init(json: JSONValue) throws {
        var reader = try ProtoJSONReader(json, message: "io.intoto.Envelope")
        payload = try reader.bytes("payload", "payload") ?? Data()
        payloadType = try reader.string("payloadType", "payload_type") ?? ""
        signatures = try reader.array("signatures", "signatures").map { element in
            var signature = try ProtoJSONReader(element, message: "io.intoto.Signature")
            let sig = try signature.bytes("sig", "sig") ?? Data()
            let keyid = try signature.string("keyid", "keyid") ?? ""
            try signature.finish()
            return Signature(sig: sig, keyid: keyid)
        }
        try reader.finish()
    }

    /// DSSE's pre-authentication encoding, the bytes a signature covers:
    /// `DSSEv1 <len(type)> <type> <len(payload)> <payload>`.
    public var preAuthenticationEncoding: Data {
        var out = Data("DSSEv1 \(payloadType.utf8.count) \(payloadType) \(payload.count) ".utf8)
        out.append(payload)
        return out
    }

    func protoJSON() -> String {
        var fields: [String] = []
        if !payload.isEmpty { fields.append("\"payload\":\"\(payload.base64EncodedString())\"") }
        if !payloadType.isEmpty { fields.append("\"payloadType\":\(JSONText.protoString(payloadType))") }
        if !signatures.isEmpty {
            let entries = signatures.map { signature -> String in
                var members: [String] = []
                if !signature.sig.isEmpty { members.append("\"sig\":\"\(signature.sig.base64EncodedString())\"") }
                if !signature.keyid.isEmpty { members.append("\"keyid\":\(JSONText.protoString(signature.keyid))") }
                return "{" + members.joined(separator: ",") + "}"
            }
            fields.append("\"signatures\":[" + entries.joined(separator: ",") + "]")
        }
        return "{" + fields.joined(separator: ",") + "}"
    }
}
