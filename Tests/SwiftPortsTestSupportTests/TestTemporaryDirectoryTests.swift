import Foundation
import Testing
@testable import SwiftPortsTestSupport

@Suite("Test temporary directory")
struct TestTemporaryDirectoryTests {
    private func path(_ url: URL) -> String { url.standardizedFileURL.path }

    @Test("the root is made under $TMPDIR, not the per-user confstr directory")
    func honorsTMPDIR() {
        let system = path(FileManager.default.temporaryDirectory)
        #if os(Windows)
        #expect(path(TestTemporaryDirectory.base(["TMPDIR": "/tmp/swiftports"])) == system)
        #else
        #expect(path(TestTemporaryDirectory.base(["TMPDIR": "/tmp/swiftports"])) == "/tmp/swiftports")
        #endif
        #expect(path(TestTemporaryDirectory.base(["TMPDIR": ""])) == system)
        #expect(path(TestTemporaryDirectory.base([:])) == system)
    }

    @Test("one root per process, in the base")
    func root() {
        let root = TestTemporaryDirectory.root
        #expect(path(root) == path(TestTemporaryDirectory.root))
        #expect(root.lastPathComponent.hasPrefix("SwiftPortsTests-"))
        #expect(path(root.deletingLastPathComponent())
            == path(TestTemporaryDirectory.base(ProcessInfo.processInfo.environment)))
        let isDirectory = try? root.resourceValues(forKeys: [.isDirectoryKey]).isDirectory
        #expect(isDirectory == true)
    }

    @Test("a scoped directory goes with its last reference")
    func scoped() throws {
        var scoped: ScopedTemporaryDirectory? = ScopedTemporaryDirectory(name: "Scoped-\(UUID().uuidString)")
        let url = try #require(scoped?.url)
        #expect(path(url.deletingLastPathComponent()) == path(TestTemporaryDirectory.root))
        let file = url.appendingPathComponent("file.txt")
        try Data("fixture\n".utf8).write(to: file)
        #expect(FileManager.default.fileExists(atPath: file.path))
        scoped = nil
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }
}
