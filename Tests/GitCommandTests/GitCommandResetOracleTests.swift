// `git reset` lists unstaged changes the way system git does (issue #359).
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

    @Test("nothing unstaged: no list and no heading", arguments: [["reset"], ["reset", "--", "file.txt"]])
    func cleanTree(arguments: [String]) async throws {
        let oracle = try GitInvocationOracle()
        defer { oracle.cleanup() }
        let repo = try await oracle.repository()
        let expected = try await oracle.compare(arguments, in: repo)
        #expect(expected.stdout.isEmpty)
    }

    @Test("an unmerged path is listed as U, next to changed ones")
    func unmergedPath() async throws {
        let oracle = try GitInvocationOracle()
        defer { oracle.cleanup() }
        let repo = try await oracle.repository()
        try write("other\n", to: "other.txt", in: repo)
        try write("z\n", to: "z.txt", in: repo)
        try await oracle.gitOK(["add", "."], in: repo)
        try await oracle.gitOK(["commit", "-q", "-m", "two"], in: repo)
        try await oracle.gitOK(["checkout", "-q", "-b", "side"], in: repo)
        try write("side\n", to: "file.txt", in: repo)
        try await oracle.gitOK(["commit", "-q", "-am", "side"], in: repo)
        try await oracle.gitOK(["checkout", "-q", "main"], in: repo)
        try write("main\n", to: "file.txt", in: repo)
        try await oracle.gitOK(["commit", "-q", "-am", "main"], in: repo)
        let merge = try await oracle.system(["merge", "side"], in: repo)
        #expect(merge.status == 1)

        let onlyUnmerged = try await oracle.compare(["reset", "--", "other.txt"], in: repo)
        #expect(onlyUnmerged.stdout.contains("U\tfile.txt"))
        try write("changed\n", to: "z.txt", in: repo)
        try await oracle.compare(["reset", "--", "other.txt"], in: repo)
    }

    @Test("a path that is not in the index is not listed, one added with -N is")
    func pathsOutsideTheIndex() async throws {
        let oracle = try GitInvocationOracle()
        defer { oracle.cleanup() }
        let repo = try await oracle.repository()
        try write("other\n", to: "other.txt", in: repo)
        try await oracle.gitOK(["add", "."], in: repo)
        try await oracle.gitOK(["commit", "-q", "-m", "two"], in: repo)
        try await oracle.gitOK(["rm", "-q", "--cached", "file.txt"], in: repo)
        let removed = try await oracle.compare(["reset", "--", "other.txt"], in: repo)
        #expect(removed.stdout.isEmpty)

        try write("new\n", to: "intended.txt", in: repo)
        try write("gone\n", to: "intended-gone.txt", in: repo)
        try await oracle.gitOK(["add", "-N", "intended.txt", "intended-gone.txt"], in: repo)
        try FileManager.default.removeItem(at: repo.appendingPathComponent("intended-gone.txt"))
        let intended = try await oracle.compare(["reset", "--", "other.txt"], in: repo)
        #expect(intended.stdout.contains("A\tintended.txt"))
    }

    enum SubmoduleChange: String, CaseIterable {
        case untrackedFile, editedFile, newCommit, newCommitIgnored, emptyDirectory, missingDirectory
    }

    @Test("a submodule is listed only when its HEAD is another commit", arguments: SubmoduleChange.allCases)
    func submodule(change: SubmoduleChange) async throws {
        let oracle = try GitInvocationOracle()
        defer { oracle.cleanup() }
        let library = try await oracle.repository("library")
        let repo = try await oracle.repository()
        try await oracle.gitOK(
            ["-c", "protocol.file.allow=always", "submodule", "--quiet", "add", library.path, "sub"], in: repo)
        try await oracle.gitOK(["commit", "-q", "-m", "submodule"], in: repo)

        let sub = repo.appendingPathComponent("sub")
        switch change {
        case .untrackedFile:
            try write("artifact\n", to: "artifact.o", in: sub)
        case .editedFile:
            try write("edited\n", to: "file.txt", in: sub)
        case .newCommit, .newCommitIgnored:
            if change == .newCommitIgnored {
                try await oracle.gitOK(["config", "submodule.sub.ignore", "all"], in: repo)
            }
            try write("next\n", to: "file.txt", in: sub)
            try await oracle.gitOK(
                ["-c", "user.name=Fixture", "-c", "user.email=fixture@example.com", "commit", "-q", "-am", "next"],
                in: sub)
        case .emptyDirectory, .missingDirectory:
            try FileManager.default.removeItem(at: sub)
            if change == .emptyDirectory {
                try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: false)
            }
        }
        for arguments in [["reset"], ["reset", "--", "file.txt"]] {
            try await oracle.compare(arguments, in: repo, fixture: oracle.root)
        }
    }

    @Test("options count before and after the commit", arguments: [
        ["reset", "HEAD~1", "-q"], ["reset", "-q", "HEAD~1"], ["reset", "HEAD~1", "--quiet"],
        ["reset", "--quiet", "HEAD~1", "--", "file.txt"], ["reset", "HEAD~1", "-q", "--", "file.txt"],
        ["reset", "HEAD~1", "--hard"], ["reset", "HEAD~1", "--hard", "-q"], ["reset", "HEAD~1", "--soft"],
        ["reset", "HEAD~1", "--mixed"]
    ])
    func optionsAroundTheCommit(arguments: [String]) async throws {
        let oracle = try GitInvocationOracle()
        defer { oracle.cleanup() }
        let repo = try await oracle.repository()
        try write("two\n", to: "file.txt", in: repo)
        try await oracle.gitOK(["commit", "-q", "-am", "two"], in: repo)
        try await oracle.compare(arguments, in: repo, state: {
            try await oracle.gitOK(["status", "--porcelain=v2", "--branch"], in: repo)
        })
    }

    @Test("without -- git decides whether the first argument is a commit or a path", arguments: [
        ["file.txt"], ["file.txt", "other.txt"], ["HEAD~1"], ["HEAD~1", "file.txt"],
        ["HEAD~1", "file.txt", "other.txt"], ["-q", "file.txt"], ["HEAD~1", "file.txt", "--", "other.txt"],
        ["*.txt"], [":/file.txt"], [":!file.txt"], [":^file.txt"], [":(top)file.txt"],
        ["--hard", "file.txt"], ["--soft", "file.txt"], ["--mixed", "file.txt"],
        ["--merge", "file.txt"], ["--keep", "file.txt"],
        ["--merge", "--", "file.txt"], ["--keep", "--", "file.txt"],
        ["--hard", "--", "file.txt"], ["--soft", "--", "file.txt"],
        ["file.txt", "--hard"], ["file.txt", "--soft"],
        ["file.txt", "--merge"], ["file.txt", "--keep"],
        ["--hard", "HEAD", "--", "file.txt"], ["--soft", "HEAD", "--", "file.txt"],
        ["HEAD^{tree}", "file.txt"], ["tree-tag", "file.txt"], ["commit-tag", "file.txt"],
        ["HEAD:file.txt", "file.txt"], ["HEAD:file.txt", "--", "file.txt"],
        ["nowhere"], ["both"], ["both", "file.txt"], ["both", "--"], ["--", "both"]
    ])
    func commitOrPath(arguments: [String]) async throws {
        let oracle = try GitInvocationOracle()
        defer { oracle.cleanup() }
        let repo = try await oracle.repository()
        for name in ["other.txt", "both"] {
            try write("one\n", to: name, in: repo)
            try await oracle.gitOK(["add", name], in: repo)
        }
        try await oracle.gitOK(["commit", "-q", "-m", "more files"], in: repo)
        try await oracle.gitOK(["branch", "both"], in: repo)
        try await oracle.gitOK(["tag", "-am", "tree", "tree-tag", "HEAD^{tree}"], in: repo)
        try await oracle.gitOK(["tag", "-am", "commit", "commit-tag", "HEAD"], in: repo)
        for name in ["file.txt", "other.txt", "both"] {
            try write("staged\n", to: name, in: repo)
            try await oracle.gitOK(["add", name], in: repo)
        }
        try await oracle.compare(["reset"] + arguments, in: repo, state: {
            try await oracle.gitOK(["status", "--porcelain=v2", "--branch"], in: repo)
        })
    }

    @Test("path reset is relative to cwd, including magic and parent paths", arguments: [
        ["file.txt"], ["."], ["--", "file.txt"], ["HEAD", "--", "."],
        ["../file.txt"], ["*.txt"], [":/file.txt"], [":!file.txt"], [":^file.txt"],
        [":(top)file.txt"], ["HEAD^{tree}", "file.txt"], ["HEAD:sub", "file.txt"],
        [":(icase)FILE.TXT"], [":(exclude,icase)FILE.TXT"]
    ])
    func pathsFromSubdirectory(arguments: [String]) async throws {
        let oracle = try GitInvocationOracle()
        defer { oracle.cleanup() }
        let repo = try await oracle.repository()
        let sub = repo.appendingPathComponent("sub")
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        try write("one\n", to: "file.txt", in: sub)
        try write("one\n", to: "other.txt", in: sub)
        try await oracle.gitOK(["add", "."], in: repo)
        try await oracle.gitOK(["commit", "-qm", "subdirectory"], in: repo)
        for directory in [repo, sub] {
            try write("staged\n", to: "file.txt", in: directory)
        }
        try write("staged\n", to: "other.txt", in: sub)
        try await oracle.gitOK(["add", "."], in: repo)
        try await oracle.compare(["reset"] + arguments, in: sub, fixture: oracle.root, state: {
            try await oracle.gitOK(["status", "--porcelain=v2", "--branch"], in: repo)
        })
    }

    @Test("raw tree ID is a path-reset source")
    func rawTreeSource() async throws {
        let oracle = try GitInvocationOracle()
        defer { oracle.cleanup() }
        let repo = try await oracle.repository()
        let tree = try await oracle.gitOK(["rev-parse", "HEAD^{tree}"], in: repo)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        try write("staged\n", to: "file.txt", in: repo)
        try await oracle.gitOK(["add", "."], in: repo)
        try await oracle.compare(["reset", tree, "file.txt"], in: repo, state: {
            try await oracle.gitOK(["status", "--porcelain=v2", "--branch"], in: repo)
        })
    }

    @Test(
        "staged typechange is restored to the tree entry in both directions",
        arguments: [
            (false, ["reset", "file.txt"]),
            (false, ["reset", "--", "file.txt"]),
            (true, ["reset", "file.txt"]),
            (true, ["reset", "--", "file.txt"])
        ])
    func stagedTypechange(symlinkInHead: Bool, arguments: [String]) async throws {
        let oracle = try GitInvocationOracle()
        defer { oracle.cleanup() }
        let repo = try await oracle.repository()
        // Case-sensitive diff preserves libgit2's DELETED-then-ADDED order when typechanges are split.
        try await oracle.gitOK(["config", "core.ignorecase", "false"], in: repo)
        let path = repo.appendingPathComponent("file.txt")
        if symlinkInHead {
            try FileManager.default.removeItem(at: path)
            try FileManager.default.createSymbolicLink(atPath: path.path, withDestinationPath: "target")
            try await oracle.gitOK(["add", "file.txt"], in: repo)
            try await oracle.gitOK(["commit", "-qm", "symlink"], in: repo)
            try FileManager.default.removeItem(at: path)
            try write("regular\n", to: "file.txt", in: repo)
        } else {
            try FileManager.default.removeItem(at: path)
            try FileManager.default.createSymbolicLink(atPath: path.path, withDestinationPath: "target")
        }
        try await oracle.gitOK(["add", "file.txt"], in: repo)
        try await oracle.compare(arguments, in: repo, state: {
            let status = try await oracle.gitOK(["status", "--porcelain=v2", "--branch"], in: repo)
            let index = try await oracle.gitOK(["ls-files", "-s"], in: repo)
            return status + index
        })
    }

    @Test(
        "pathspecs above the repository root fail and leave the index unchanged",
        arguments: [
            (false, [".."]), (false, ["--", ".."]),
            (false, ["../file.txt"]), (false, ["--", "../file.txt"]),
            (false, ["../missing.txt"]), (false, ["--", "../missing.txt"]),
            (true, ["../.."]), (true, ["--", "../.."]),
            (true, ["../../file.txt"]), (true, ["--", "../../file.txt"]),
            (true, [".."]), (true, ["--", ".."])
        ])
    func parentTraversalPathspecs(inSubdirectory: Bool, arguments: [String]) async throws {
        let oracle = try GitInvocationOracle()
        defer { oracle.cleanup() }
        let repo = try await oracle.repository()
        let sub = repo.appendingPathComponent("sub")
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        try write("one\n", to: "file.txt", in: sub)
        try await oracle.gitOK(["add", "."], in: repo)
        try await oracle.gitOK(["commit", "-qm", "sub"], in: repo)
        // Place a real file outside the repo so ../file.txt and ../../file.txt pass isFile without --.
        try write("outside\n", to: "file.txt", in: oracle.root)
        for directory in [repo, sub] {
            try write("staged\n", to: "file.txt", in: directory)
        }
        try await oracle.gitOK(["add", "."], in: repo)
        let cwd = inSubdirectory ? sub : repo
        try await oracle.compare(["reset"] + arguments, in: cwd, fixture: oracle.root, state: {
            try await oracle.gitOK(["status", "--porcelain=v2", "--branch"], in: repo)
        })
    }

    @Test(
        "literal and top empty pathspecs match git",
        arguments: [
            (false, [":(literal)."]), (false, ["--", ":(literal)."]),
            (false, [":(literal)"]), (false, [":(literal)*"]),
            (false, [":/"]), (false, [":(top)."]),
            (true, [":(literal)."]), (true, [":(literal,top)."]), (true, [":/"])
        ])
    func literalAndTopEmptyPathspecs(inSubdirectory: Bool, arguments: [String]) async throws {
        let oracle = try GitInvocationOracle()
        defer { oracle.cleanup() }
        let repo = try await oracle.repository()
        let sub = repo.appendingPathComponent("sub")
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        try write("star\n", to: "*", in: repo)
        try write("one\n", to: "file.txt", in: sub)
        try await oracle.gitOK(["add", "."], in: repo)
        try await oracle.gitOK(["commit", "-qm", "star and sub"], in: repo)
        try write("staged\n", to: "file.txt", in: repo)
        try write("staged\n", to: "*", in: repo)
        try write("staged\n", to: "file.txt", in: sub)
        try await oracle.gitOK(["add", "."], in: repo)
        let cwd = inSubdirectory ? sub : repo
        try await oracle.compare(["reset"] + arguments, in: cwd, fixture: oracle.root, state: {
            try await oracle.gitOK(["status", "--porcelain=v2", "--branch"], in: repo)
        })
    }

    @Test("absolute symlink pathspec preserves unrelated staged content",
          arguments: [".", "file.txt"], [false, true])
    func absoluteSymlinkPathspec(destination: String, separator: Bool) async throws {
        let oracle = try GitInvocationOracle()
        defer { oracle.cleanup() }
        let repo = try await oracle.repository()
        let link = repo.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "missing")
        try await oracle.gitOK(["add", "link"], in: repo)
        try await oracle.gitOK(["commit", "-qm", "tracked link"], in: repo)
        try FileManager.default.removeItem(at: link)
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: destination)
        try write("staged snapshot\n", to: "file.txt", in: repo)
        try await oracle.gitOK(["add", "link", "file.txt"], in: repo)
        try write("unstaged content\n", to: "file.txt", in: repo)

        // Also exercise a filesystem alias before the repository root: it must
        // resolve that prefix while preserving the tracked `link` suffix.
        let alias = oracle.root.appendingPathComponent("alias")
        try FileManager.default.createSymbolicLink(atPath: alias.path, withDestinationPath: repo.path)
        for path in [link.path, alias.appendingPathComponent("link").path] {
            let arguments = ["reset"] + (separator ? ["--"] : []) + [path]
            let expected = try await oracle.compare(arguments, in: repo, state: {
                let index = try await oracle.gitOK(["ls-files", "-s"], in: repo)
                let snapshot = try await oracle.gitOK(["show", ":file.txt"], in: repo)
                #expect(snapshot == "staged snapshot\n")
                return index + snapshot
            })
            #expect(expected.status == 0)
        }
    }

    private func write(_ text: String, to name: String, in directory: URL) throws {
        try Data(text.utf8).write(to: directory.appendingPathComponent(name))
    }
}
#endif
