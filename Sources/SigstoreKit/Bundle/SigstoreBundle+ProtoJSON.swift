import Foundation

extension SigstoreBundle {
    /// The bundle as compact protobuf JSON — what upstream's
    /// `json.Marshal(bundle)` writes: fields in `.proto` declaration
    /// order, default values omitted, 64-bit integers as strings and bytes
    /// as padded standard base64.
    public func protoJSON() -> String {
        var fields: [String] = []
        if !mediaType.isEmpty { fields.append("\"mediaType\":\(JSONText.protoString(mediaType))") }
        if let verificationMaterial {
            fields.append("\"verificationMaterial\":" + verificationMaterial.protoJSON())
        }
        switch content {
        case .messageSignature(let signature): fields.append("\"messageSignature\":" + signature.protoJSON())
        case .dsseEnvelope(let envelope): fields.append("\"dsseEnvelope\":" + envelope.protoJSON())
        case nil: break
        }
        return "{" + fields.joined(separator: ",") + "}"
    }
}
