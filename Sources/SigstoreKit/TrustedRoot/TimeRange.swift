import Foundation

/// `dev.sigstore.common.v1.TimeRange`, with protobuf `Timestamp` strings.
struct TimeRange {
    var start: Date?
    var end: Date?

    init(json: JSONValue) throws {
        var reader = try ProtoJSONReader(json, message: "dev.sigstore.common.v1.TimeRange")
        start = try Self.timestamp(try reader.string("start", "start"))
        end = try Self.timestamp(try reader.string("end", "end"))
        try reader.finish()
    }

    private static func timestamp(_ text: String?) throws -> Date? {
        guard let text else { return nil }
        guard let date = RFC3339.date(from: text) else {
            throw SigstoreError("proto: invalid google.protobuf.Timestamp value \"\(text)\"")
        }
        return date
    }
}
