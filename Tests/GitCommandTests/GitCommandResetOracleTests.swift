// `git reset` lists unstaged changes the way system git does (issue #359):
// a moved file is the old path deleted, with or without a later edit,
// in the main checkout and in a linked worktree, with and without paths.
#if os(macOS) || os(Linux)
import Foundation
import Testing

@Suite("git reset listing matches system git")
struct GitCommandResetOracleTests {
    @Test(
        "moved files list the old path as deleted",
        arguments: [
            (false, false, false), (false, false, true),
            (false, true, false), (false, true, true),
            (true, false, false), (true, false, true),
            (true, true, false), (true, true, true)
        ])
    func movedFileListing(edited: Bool, linkedWorktree: Bool, withPaths: Bool) async throws {
        let oracle = try GitInvocationOracle()
        defer { oracle.cleanup() }
        let repo = try await oracle.repository()
        try Data("hello\n".utf8).write(to: repo.appendingPathComponent("old.txt"))
        try await oracle.gitOK(["add", "old.txt"], in: repo)
        try await oracle.gitOK(["commit", "-q", "-m", "old"], in: repo)

        let directory: URL
        if linkedWorktree {
            let worktree = oracle.root.appendingPathComponent("wt")
            try await oracle.gitOK(
                ["worktree", "add", "-q", "-b", "other", worktree.path], in: repo)
            directory = worktree
        } else {
            directory = repo
        }

        try await oracle.gitOK(["mv", "old.txt", "new.txt"], in: directory)
        if edited {
            let newFile = directory.appendingPathComponent("new.txt")
            let existing = try String(contentsOf: newFile, encoding: .utf8)
            try Data((existing + "edit\n").utf8).write(to: newFile)
        }

        let arguments = withPaths
            ? ["reset", "--", "old.txt", "new.txt"]
            : ["reset"]
        try await oracle.compare(arguments, in: directory, fixture: oracle.root)
    }
}
#endif
