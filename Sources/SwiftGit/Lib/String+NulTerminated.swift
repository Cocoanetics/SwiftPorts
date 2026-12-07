extension String {
    /// Decode a C buffer libgit2 filled: the UTF-8 bytes before its first NUL,
    /// or all of them when there is none — what `String(cString:)` read.
    init(nulTerminated buffer: [CChar]) {
        self.init(decoding: buffer.prefix { $0 != 0 }.map { UInt8(truncatingIfNeeded: $0) }, as: UTF8.self)
    }
}
