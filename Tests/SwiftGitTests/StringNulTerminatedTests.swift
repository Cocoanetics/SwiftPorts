import Testing
@testable import SwiftGit

@Suite("decoding a NUL-terminated C buffer")
struct StringNulTerminatedTests {

    private static func buffer(_ text: String, capacity: Int, fill: CChar = 0) -> [CChar] {
        var buffer = [CChar](repeating: fill, count: capacity)
        for (index, byte) in text.utf8.enumerated() { buffer[index] = CChar(truncatingIfNeeded: byte) }
        buffer[text.utf8.count] = 0
        return buffer
    }

    /// Reads up to the first NUL and no further, as `String(cString:)` did —
    /// bytes a C callee left after the terminator are not part of the value.
    @Test func stopsAtTheFirstNul() {
        #expect(String(nulTerminated: Self.buffer("refs/heads/main", capacity: 32, fill: 0x41))
            == "refs/heads/main")
        #expect(String(nulTerminated: Self.buffer("", capacity: 8, fill: 0x41)) == "")
    }

    /// Multi-byte UTF-8 survives the `CChar` → `UInt8` reinterpretation.
    @Test func decodesUTF8() {
        #expect(String(nulTerminated: Self.buffer("/home/zoë/日本", capacity: 64)) == "/home/zoë/日本")
    }

    /// A buffer with no terminator is read whole — tolerated here, where
    /// `String(cString:)` trapped.
    @Test func unterminatedBufferIsReadWhole() {
        #expect(String(nulTerminated: Array("abc".utf8).map { CChar(truncatingIfNeeded: $0) }) == "abc")
    }
}
