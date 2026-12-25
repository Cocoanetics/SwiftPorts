import ArgumentParser
import ShellKit
import Foundation
import SwiftGit

struct Reset: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "reset",
        abstract: "Reset current HEAD to the specified state.",
        discussion: """
            Three whole-tree forms:
              git reset [--mixed] [<commit>]   move HEAD + reset index
              git reset --soft <commit>        move HEAD only
              git reset --hard <commit>        move HEAD + index + workdir

            Per-path form (no HEAD movement):
              git reset [<commit>] -- <paths>  copy <paths> from <commit>'s tree
                                               into the index (unstage)
            """
    )

    @Flag(name: .customLong("soft"),
          help: "Move HEAD only; index + working tree untouched.")
    var soft: Bool = false

    @Flag(name: .customLong("mixed"),
          help: "Move HEAD + reset index (default).")
    var mixed: Bool = false

    @Flag(name: .customLong("hard"),
          help: "Move HEAD + reset index + reset working tree (destructive).")
    var hard: Bool = false

    @Argument(parsing: .captureForPassthrough,
              help: "Optional <commit> followed by `-- <paths>`.")
    var rest: [String] = []

    func validate() throws {
        let modeFlags = [soft, mixed, hard].filter { $0 }.count
        if modeFlags > 1 {
            throw ValidationError("--soft / --mixed / --hard are mutually exclusive")
        }
    }

    func run() async throws {
        let (commitArg, paths) = Self.split(rest)
        let target = commitArg ?? "HEAD"
        let client = CommandContext.gitClient()

        if !paths.isEmpty {
            // Per-path form. Mode flags don't apply here — real git
            // ignores them with a warning. We silently ignore to keep
            // exit codes clean.
            _ = try await client.reset(paths: paths, from: target)
            try await Self.reportUnstagedChanges(from: client)
            return
        }

        let mode: ResetMode = soft ? .soft : (hard ? .hard : .mixed)
        let outcome: ResetOutcome
        do {
            outcome = try await client.reset(to: target, mode: mode)
        } catch is Libgit2Error {
            // Real git distinguishes "unknown revision" from "not a path";
            // libgit2 lumps them. Emit the closer-to-real-git message.
            throw CLIError.stderr(
                "fatal: ambiguous argument '\(target)': unknown revision or path not in the working tree.",
                exitCode: 128)
        }

        // Hard reset prints git's HEAD summary. Soft stays silent.
        if case let .wholeTree(_, shortSHA, subject, mode) = outcome, mode == .hard {
            Shell.print("HEAD is now at \(shortSHA) \(subject)")
        }

        // Mixed reset (the default) lists what is still unstaged, as git does.
        if mode == .mixed {
            try await Self.reportUnstagedChanges(from: client)
        }
    }

    /// Split into (optional commit-ish, paths). With `--`, anything
    /// before is the commit and after is paths. Without `--`, all
    /// positionals collapse to the commit (single token) — real git's
    /// `<commit> <paths>` form requires the explicit separator.
    static func split(_ args: [String]) -> (commit: String?, paths: [String]) {
        if let sep = args.firstIndex(of: "--") {
            let pre = Array(args[..<sep])
            let post = Array(args[(sep + 1)...])
            return (pre.first, post)
        }
        return (args.first, [])
    }

    /// git's "Unstaged changes after reset:" block. Printed only when
    /// something is unstaged. A work-tree rename is listed as the old
    /// path deleted: git does not detect that rename here, so the new
    /// path is untracked and stays off the list.
    private static func reportUnstagedChanges(from client: GitClient) async throws {
        let report = try await client.status()
        var lines: [(path: String, letter: Character)] = []
        for entry in report.unstagedEntries {
            if entry.workdirState == .renamed, let oldPath = entry.oldPath {
                lines.append((oldPath, "D"))
            } else {
                lines.append((entry.path, entry.workdirState.letter))
            }
        }
        guard !lines.isEmpty else { return }
        lines.sort { $0.path < $1.path }
        let stderr = Shell.current.stderr
        stderr.write(Data("Unstaged changes after reset:\n".utf8))
        for line in lines {
            stderr.write(Data("\(line.letter)\t\(line.path)\n".utf8))
        }
    }
}
