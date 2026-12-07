// macOS backs ZstdKit with facebook/zstd compiled from source (issue #320),
// so libzstd's symbols must resolve inside this image, never in a Homebrew
// (or any other) libzstd dylib built for a newer macOS than the package's.
#if os(macOS)

import Darwin
import Foundation
import libzstd
import Testing

@Suite struct ZstdLinkageTests {
    @Test func libzstdIsCompiledIn() throws {
        let symbol: @convention(c) () -> UInt32 = ZSTD_versionNumber
        var info = Dl_info()
        let found = dladdr(unsafeBitCast(symbol, to: UnsafeRawPointer.self), &info)
        try #require(found != 0)
        let image = String(cString: try #require(info.dli_fname))
        #expect(!image.hasPrefix("/opt/homebrew/"))
        #expect(!image.hasPrefix("/usr/local/"))
        #expect(!URL(fileURLWithPath: image).lastPathComponent.hasPrefix("libzstd"))
    }
}

#endif
