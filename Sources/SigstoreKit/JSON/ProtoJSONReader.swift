import Foundation

/// Reads one protobuf-JSON message the way `protojson.Unmarshal` does:
/// each field may be spelled with its JSON name or its proto name, `null`
/// means unset, 64-bit integers may be strings, bytes are base64 (standard
/// or URL alphabet, padding optional), and an unknown field is an error.
struct ProtoJSONReader {
    private let members: [String: JSONValue]
    private let messageName: String
    private var consumed: Set<String> = []

    init(_ value: JSONValue, message: String) throws {
        guard let members = value.objectValue else {
            throw SigstoreError("proto: invalid value for \(message): expected object")
        }
        self.members = members
        self.messageName = message
    }

    /// The raw value of a field, nil when absent or `null`.
    mutating func value(_ jsonName: String, _ protoName: String) throws -> JSONValue? {
        let names = jsonName == protoName ? [jsonName] : [jsonName, protoName]
        let present = names.filter { members[$0] != nil }
        guard !present.isEmpty else { return nil }
        guard present.count == 1 else {
            throw SigstoreError("proto: duplicate field \"\(protoName)\" in \(messageName)")
        }
        consumed.insert(present[0])
        let value = members[present[0]]!
        if case .null = value { return nil }
        return value
    }

    mutating func string(_ jsonName: String, _ protoName: String) throws -> String? {
        guard let value = try value(jsonName, protoName) else { return nil }
        guard let string = value.stringValue else {
            throw SigstoreError("proto: invalid value for string field \(protoName): \(value.compactText())")
        }
        return string
    }

    mutating func int64(_ jsonName: String, _ protoName: String) throws -> Int64? {
        guard let value = try value(jsonName, protoName) else { return nil }
        let text: String
        switch value {
        case .string(let string): text = string
        case .number(let literal): text = literal
        default: text = ""
        }
        if let integer = Int64(text) { return integer }
        if let double = Double(text), double == double.rounded(), Swift.abs(double) < 9.2e18 {
            return Int64(double)
        }
        throw SigstoreError("proto: invalid value for int64 field \(protoName): \(value.compactText())")
    }

    mutating func bytes(_ jsonName: String, _ protoName: String) throws -> Data? {
        guard let value = try value(jsonName, protoName) else { return nil }
        guard let text = value.stringValue, let data = Base64.decodeLenient(text) else {
            throw SigstoreError("proto: invalid value for bytes field \(protoName): \(value.compactText())")
        }
        return data
    }

    mutating func message(_ jsonName: String, _ protoName: String) throws -> JSONValue? {
        try value(jsonName, protoName)
    }

    mutating func array(_ jsonName: String, _ protoName: String) throws -> [JSONValue] {
        guard let value = try value(jsonName, protoName) else { return [] }
        guard let elements = value.arrayValue else {
            throw SigstoreError("proto: invalid value for repeated field \(protoName): \(value.compactText())")
        }
        return elements
    }

    /// Fails on any member no getter asked for.
    func finish() throws {
        if let unknown = members.keys.sorted().first(where: { !consumed.contains($0) }) {
            throw SigstoreError("proto: unknown field \"\(unknown)\"")
        }
    }
}
