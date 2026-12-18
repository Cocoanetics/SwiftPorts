import Foundation

/// An in-toto v1 statement (`in_toto_attestation.v1.Statement`): the
/// subjects an attestation is about, its predicate type and predicate.
public struct InTotoStatement: Sendable, Equatable {
    public var type: String
    public var subject: [ResourceDescriptor]
    public var predicateType: String
    /// The predicate object, nil when absent.
    public var predicate: JSONValue?

    /// `in_toto_attestation.v1.ResourceDescriptor`.
    public struct ResourceDescriptor: Sendable, Equatable {
        public var name: String
        public var uri: String
        public var digest: [String: String]
        public var content: Data
        public var downloadLocation: String
        public var mediaType: String
        public var annotations: JSONValue?

        init(json: JSONValue) throws {
            var reader = try ProtoJSONReader(json, message: "in_toto_attestation.v1.ResourceDescriptor")
            name = try reader.string("name", "name") ?? ""
            uri = try reader.string("uri", "uri") ?? ""
            var digests: [String: String] = [:]
            if let digest = try reader.message("digest", "digest") {
                guard let members = digest.objectValue else {
                    throw SigstoreError("proto: invalid value for map field digest")
                }
                for (algorithm, value) in members {
                    guard let hex = value.stringValue else {
                        throw SigstoreError("proto: invalid value for string field digest")
                    }
                    digests[algorithm] = hex
                }
            }
            digest = digests
            content = try reader.bytes("content", "content") ?? Data()
            downloadLocation = try reader.string("downloadLocation", "download_location") ?? ""
            mediaType = try reader.string("mediaType", "media_type") ?? ""
            annotations = try reader.message("annotations", "annotations")
            try reader.finish()
        }

        func protoJSON() -> String {
            var fields: [String] = []
            if !name.isEmpty { fields.append("\"name\":\(JSONText.protoString(name))") }
            if !uri.isEmpty { fields.append("\"uri\":\(JSONText.protoString(uri))") }
            if !digest.isEmpty {
                let members = digest.keys.sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) }.map {
                    "\(JSONText.protoString($0)):\(JSONText.protoString(digest[$0]!))"
                }
                fields.append("\"digest\":{" + members.joined(separator: ",") + "}")
            }
            if !content.isEmpty { fields.append("\"content\":\"\(content.base64EncodedString())\"") }
            if !downloadLocation.isEmpty {
                fields.append("\"downloadLocation\":\(JSONText.protoString(downloadLocation))")
            }
            if !mediaType.isEmpty { fields.append("\"mediaType\":\(JSONText.protoString(mediaType))") }
            if let annotations { fields.append("\"annotations\":" + annotations.protoStructText()) }
            return "{" + fields.joined(separator: ",") + "}"
        }
    }

    /// Strict protobuf-JSON parse, as `protojson.Unmarshal` into the
    /// generated statement type: unknown fields are errors and the
    /// predicate must be an object.
    public init(json data: Data) throws {
        var reader = try ProtoJSONReader(try JSONValue.parse(data), message: "in_toto_attestation.v1.Statement")
        type = try reader.string("_type", "type") ?? ""
        subject = try reader.array("subject", "subject").map(ResourceDescriptor.init(json:))
        predicateType = try reader.string("predicateType", "predicate_type") ?? ""
        predicate = try reader.message("predicate", "predicate")
        if let predicate, predicate.objectValue == nil {
            throw SigstoreError("proto: invalid value for google.protobuf.Struct predicate")
        }
        try reader.finish()
    }

    /// The statement as `protojson` writes it.
    public func protoJSON() -> String {
        var fields: [String] = []
        if !type.isEmpty { fields.append("\"_type\":\(JSONText.protoString(type))") }
        if !subject.isEmpty {
            fields.append("\"subject\":[" + subject.map { $0.protoJSON() }.joined(separator: ",") + "]")
        }
        if !predicateType.isEmpty { fields.append("\"predicateType\":\(JSONText.protoString(predicateType))") }
        if let predicate { fields.append("\"predicate\":" + predicate.protoStructText()) }
        return "{" + fields.joined(separator: ",") + "}"
    }
}
