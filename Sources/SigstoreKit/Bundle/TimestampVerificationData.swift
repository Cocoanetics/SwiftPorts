import Foundation

/// `dev.sigstore.bundle.v1.TimestampVerificationData`.
public struct TimestampVerificationData: Sendable, Equatable {
    /// DER `TimeStampResp` structures (RFC 3161 §2.4.2).
    public var rfc3161Timestamps: [Data]

    public init(rfc3161Timestamps: [Data]) {
        self.rfc3161Timestamps = rfc3161Timestamps
    }

    init(json: JSONValue) throws {
        var reader = try ProtoJSONReader(json, message: "dev.sigstore.bundle.v1.TimestampVerificationData")
        rfc3161Timestamps = try reader.array("rfc3161Timestamps", "rfc3161_timestamps").map { element in
            var timestamp = try ProtoJSONReader(element, message: "dev.sigstore.common.v1.RFC3161SignedTimestamp")
            let bytes = try timestamp.bytes("signedTimestamp", "signed_timestamp") ?? Data()
            try timestamp.finish()
            return bytes
        }
        try reader.finish()
    }

    func protoJSON() -> String {
        guard !rfc3161Timestamps.isEmpty else { return "{}" }
        let timestamps = rfc3161Timestamps.map { bytes in
            bytes.isEmpty ? "{}" : "{\"signedTimestamp\":\"\(bytes.base64EncodedString())\"}"
        }
        return "{\"rfc3161Timestamps\":[" + timestamps.joined(separator: ",") + "]}"
    }
}
