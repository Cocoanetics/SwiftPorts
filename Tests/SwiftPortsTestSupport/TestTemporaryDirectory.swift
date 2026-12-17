// Where test fixtures are made (#340). Apple's `FileManager.temporaryDirectory`
// and `NSTemporaryDirectory()` are the per-user `confstr` directory whatever
// `$TMPDIR` says, so a runner's per-run `$TMPDIR` never held fixtures made
// there, and those without their own cleanup stayed in the user's temporary
// directory for good.
import Foundation

/// One directory per test process for fixtures, removed when the process exits.
public enum TestTemporaryDirectory {
    /// This process's root, made on first use.
    public static var root: URL { scope.root }

    /// The root, and the process that removes it at exit: never a child
    /// forked from it, which would take the parent's fixtures along.
    private static let scope: (root: URL, owner: Int32) = {
        let root = base(ProcessInfo.processInfo.environment)
            .appendingPathComponent("SwiftPortsTests-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        atexit {
            guard ProcessInfo.processInfo.processIdentifier == scope.owner else { return }
            try? FileManager.default.removeItem(at: scope.root)
        }
        return (root, ProcessInfo.processInfo.processIdentifier)
    }()

    /// Where the root is made: `$TMPDIR` in `environment` when set, else the
    /// system's temporary directory. Windows names that with `TMP` / `TEMP`,
    /// which `FileManager` reads already; a `$TMPDIR` there is a POSIX shell's.
    static func base(_ environment: [String: String]) -> URL {
        #if !os(Windows)
        if let path = environment["TMPDIR"], !path.isEmpty {
            return URL(fileURLWithPath: path, isDirectory: true)
        }
        #endif
        return FileManager.default.temporaryDirectory
    }
}
