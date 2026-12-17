import Foundation

/// A parsed JSON document.
///
/// Sigstore's formats are protobuf JSON, TUF metadata is signed as
/// canonical JSON, and in-toto predicates are free-form — none of which
/// `Codable` reproduces byte for byte. Numbers therefore keep their source
/// text: integers re-encode exactly (TUF signatures cover them) and floats
/// can be re-printed the way Go's encoders print them.
public indirect enum JSONValue: Sendable, Hashable {
    case null
    case bool(Bool)
    /// The number's literal text, as it appeared in the document.
    case number(String)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    /// The members of an object, or nil for any other value.
    public var objectValue: [String: JSONValue]? {
        if case .object(let members) = self { return members }
        return nil
    }

    /// The elements of an array, or nil for any other value.
    public var arrayValue: [JSONValue]? {
        if case .array(let elements) = self { return elements }
        return nil
    }

    /// The string, or nil for any other value.
    public var stringValue: String? {
        if case .string(let string) = self { return string }
        return nil
    }

    /// The member named `key` of an object.
    public subscript(key: String) -> JSONValue? {
        objectValue?[key]
    }
}
