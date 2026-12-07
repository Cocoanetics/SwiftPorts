extension String {
    /// Decode a C buffer libgit2 filled: the UTF-8 bytes before its first NUL,
    /// as `String(cString:)` read them. Unlike `String(cString:)`, which traps
    /// on a buffer with no NUL, a missing terminator is tolerated and the whole
    /// buffer is decoded.
    init(nulTerminated buffer: [CChar]) {
        self.init(decoding: buffer.prefix { $0 != 0 }.map { UInt8(truncatingIfNeeded: $0) }, as: UTF8.self)
    }
}
