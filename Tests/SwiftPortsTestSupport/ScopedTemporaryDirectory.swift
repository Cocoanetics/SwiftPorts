import Foundation

/// A directory in ``TestTemporaryDirectory/root`` that is removed with its
/// last reference, so a fixture a test holds — a suite instance's stored
/// property, say — goes when the test does rather than at process exit.
public final class ScopedTemporaryDirectory: Sendable {
    public let url: URL

    /// Makes `name` in the root.
    public init(name: String) {
        url = TestTemporaryDirectory.root.appendingPathComponent(name, isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: url)
    }
}
