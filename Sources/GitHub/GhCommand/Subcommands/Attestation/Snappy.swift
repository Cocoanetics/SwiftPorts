import Foundation

/// Snappy block-format decoding (`klauspost/compress/snappy.Decode`):
/// the attestations API stores bundles behind `bundle_url` as
/// snappy-compressed JSON.
enum Snappy {
    struct CorruptInput: Error, CustomStringConvertible {
        var description: String { "snappy: corrupt input" }
    }

    private static let maxDecodedLength = 0xFFFF_FFFF

    static func decode(_ input: Data) throws -> Data {
        let source = [UInt8](input)
        var index = 0
        var length = 0
        var shift = 0
        while true {
            guard index < source.count, shift <= 28 else { throw CorruptInput() }
            let byte = source[index]
            index += 1
            length |= Int(byte & 0x7F) << shift
            if byte < 0x80 { break }
            shift += 7
        }
        guard length <= maxDecodedLength else { throw CorruptInput() }

        var output = [UInt8]()
        output.reserveCapacity(length)
        while index < source.count {
            let tag = source[index]
            index += 1
            switch tag & 0x03 {
            case 0:
                var literal = Int(tag >> 2)
                if literal >= 60 {
                    let extra = literal - 59
                    guard index + extra <= source.count else { throw CorruptInput() }
                    literal = 0
                    for offset in 0..<extra { literal |= Int(source[index + offset]) << (8 * offset) }
                    index += extra
                }
                literal += 1
                guard literal > 0, index + literal <= source.count, output.count + literal <= length else {
                    throw CorruptInput()
                }
                output.append(contentsOf: source[index..<index + literal])
                index += literal
            case 1:
                guard index < source.count else { throw CorruptInput() }
                let count = 4 + Int((tag >> 2) & 0x07)
                let offset = Int(tag & 0xE0) << 3 | Int(source[index])
                index += 1
                try copy(&output, offset: offset, count: count, limit: length)
            case 2:
                guard index + 2 <= source.count else { throw CorruptInput() }
                let count = 1 + Int(tag >> 2)
                let offset = Int(source[index]) | Int(source[index + 1]) << 8
                index += 2
                try copy(&output, offset: offset, count: count, limit: length)
            default:
                guard index + 4 <= source.count else { throw CorruptInput() }
                let count = 1 + Int(tag >> 2)
                var offset = 0
                for byte in 0..<4 { offset |= Int(source[index + byte]) << (8 * byte) }
                index += 4
                try copy(&output, offset: offset, count: count, limit: length)
            }
        }
        guard output.count == length else { throw CorruptInput() }
        return Data(output)
    }

    private static func copy(_ output: inout [UInt8], offset: Int, count: Int, limit: Int) throws {
        guard offset > 0, offset <= output.count, output.count + count <= limit else { throw CorruptInput() }
        let start = output.count - offset
        for position in 0..<count {
            output.append(output[start + position])
        }
    }
}
