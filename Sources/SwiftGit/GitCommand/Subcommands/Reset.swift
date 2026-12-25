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

    @Flag(name: [.customShort("q"), .customLong("quiet")],
          help: "Report only errors.")
    var quiet: Bool = false

    @Argument(parsing: .captureForPassthrough,
              help: "Optional <commit> followed by `-- <paths>`.")
    var rest: [String] = []

    func validate() throws {
        _ = try invocation()
    }

    func run() async throws {
        let asked = try invocation()
        let (mode, quiet, paths) = (asked.mode, asked.quiet, asked.paths)
        let target = asked.commit ?? "HEAD"
        let client = CommandContext.gitClient()

        if !paths.isEmpty {
            // Per-path form. Mode flags don't apply here — real git
            // ignores them with a warning. We silently ignore to keep
            // exit codes clean.
            _ = try await client.reset(paths: paths, from: target)
            if !quiet { try await Self.reportUnstagedChanges(from: client) }
            return
        }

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

        if quiet { return }

        // Hard reset prints git's HEAD summary. Soft stays silent.
        if case let .wholeTree(_, shortSHA, subject, mode) = outcome, mode == .hard {
            Shell.print("HEAD is now at \(shortSHA) \(subject)")
        }

        // Mixed reset (the default) lists what is still unstaged, as git does.
        if mode == .mixed {
            try await Self.reportUnstagedChanges(from: client)
        }
    }

    /// What the arguments ask for, once options after the commit are taken out of them.
    private struct Invocation {
        let mode: ResetMode
        let quiet: Bool
        let commit: String?
        let paths: [String]
    }

    /// Reads the arguments. `.captureForPassthrough` stops parsing at the first
    /// positional, so in `git reset HEAD~1 -q` the option is still in `rest`. One that this
    /// command does not have is an error: without it the reset would do something else.
    private func invocation() throws -> Invocation {
        var quiet = quiet
        var modes: Set<ResetMode> = []
        if soft { modes.insert(.soft) }
        if mixed { modes.insert(.mixed) }
        if hard { modes.insert(.hard) }
        let end = rest.firstIndex(of: "--") ?? rest.endIndex
        var positionals: [String] = []
        for token in rest[..<end] {
            switch token {
            case "-q", "--quiet": quiet = true
            case "--soft": modes.insert(.soft)
            case "--mixed": modes.insert(.mixed)
            case "--hard": modes.insert(.hard)
            case _ where token.hasPrefix("-") && token != "-":
                throw ValidationError("Unknown option '\(token)'")
            default: positionals.append(token)
            }
        }
        if modes.count > 1 {
            throw ValidationError("--soft / --mixed / --hard are mutually exclusive")
        }
        let (commit, paths) = Self.split(positionals + rest[end...])
        return Invocation(mode: modes.first ?? .mixed, quiet: quiet, commit: commit, paths: paths)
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

    /// git's "Unstaged changes after reset:" block, printed only when something is unstaged.
    private static func reportUnstagedChanges(from client: GitClient) async throws {
        let lines = try await client.unstagedAfterReset()
        guard !lines.isEmpty else { return }
        Shell.print("Unstaged changes after reset:")
        for line in lines {
            Shell.print("\(line.letter)\t\(line.path)")
        }
    }
}
