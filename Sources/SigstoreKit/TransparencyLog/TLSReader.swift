import Foundation

/// Reads TLS presentation-language structures (RFC 8446 §3), as RFC 6962
/// encodes SCTs.
struct TLSReader {
    private let bytes: [UInt8]
    private var offset = 0

    init(_ bytes: [UInt8]) {
        self.bytes = bytes
    }

    var isAtEnd: Bool { offset == bytes.count }

    var remaining: [UInt8] { Array(bytes[offset...]) }

    mutating func byte() throws -> UInt8 {
        try bytes(1)[0]
    }

    mutating func bytes(_ count: Int) throws -> [UInt8] {
        guard count >= 0, bytes.count - offset >= count else { throw SigstoreError("tls: truncated data") }
        defer { offset += count }
        return Array(bytes[offset..<offset + count])
    }

    /// A big-endian unsigned integer of `width` bytes.
    mutating func integer(_ width: Int) throws -> UInt64 {
        try bytes(width).reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
    }

    /// A variable-length vector with a `lengthBytes`-byte length prefix.
    mutating func vector(lengthBytes: Int) throws -> TLSReader {
        let length = Int(try integer(lengthBytes))
        return TLSReader(try bytes(length))
    }
}
