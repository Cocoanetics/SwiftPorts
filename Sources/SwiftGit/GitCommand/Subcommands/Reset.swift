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
              git reset [<tree-ish>] [--] <paths>  copy <paths> from <tree-ish>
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

    @Flag(name: .customLong("merge"), help: "Reset while preserving local changes.")
    var merge: Bool = false

    @Flag(name: .customLong("keep"), help: "Reset while keeping local changes.")
    var keep: Bool = false

    @Flag(name: [.customShort("q"), .customLong("quiet")],
          help: "Report only errors.")
    var quiet: Bool = false

    @Argument(parsing: .captureForPassthrough,
              help: "Optional <commit>, then optional <paths>; `--` separates the two.")
    var rest: [String] = []

    func validate() throws {
        _ = try invocation()
    }

    func run() async throws {
        let asked = try invocation()
        let (mode, quiet) = (asked.mode, asked.quiet)
        let client = CommandContext.gitClient()
        let (commit, paths) = try await Self.commitAndPaths(asked, client: client)
        let target = commit ?? "HEAD"

        if !paths.isEmpty {
            guard mode == .mixed, asked.otherMode == nil else {
                let name = asked.otherMode ?? (mode == .hard ? "hard" : "soft")
                throw CLIError.stderr("fatal: Cannot do \(name) reset with paths.", exitCode: 128)
            }
            if asked.explicitMixed {
                let warning = "warning: --mixed with paths is deprecated; use 'git reset -- <paths>' instead.\n"
                Shell.current.stderr.write(Data(warning.utf8))
            }
            do {
                try await client.resetPaths(paths, from: target)
            } catch let error as ResetPathError {
                throw Self.pathError(error)
            }
            if !quiet { try await Self.reportUnstagedChanges(from: client) }
            return
        }

        if let mode = asked.otherMode {
            throw ValidationError("--\(mode) without paths is not supported")
        }
        let outcome: ResetOutcome
        do {
            outcome = try await client.reset(to: target, mode: mode)
        } catch is Libgit2Error {
            // Real git distinguishes "unknown revision" from "not a path";
            // libgit2 lumps them. Emit the closer-to-real-git message.
            throw Self.ambiguous(target, "unknown revision or path not in the working tree.")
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
        let explicitMixed: Bool
        let otherMode: String?
        /// The arguments that are no options, up to `--`: a commit, paths, or both.
        let arguments: [String]
        /// What stands after `--`, nil without one.
        let paths: [String]?
    }

    /// Reads the arguments. `.captureForPassthrough` stops parsing at the first
    /// positional, so in `git reset HEAD~1 -q` the option is still in `rest`. One that this
    /// command does not have is an error: without it the reset would do something else.
    private func invocation() throws -> Invocation {
        var quiet = quiet
        var otherModes: Set<String> = []
        if merge { otherModes.insert("merge") }
        if keep { otherModes.insert("keep") }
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
            case "--merge": otherModes.insert("merge")
            case "--keep": otherModes.insert("keep")
            case _ where token.hasPrefix("-") && token != "-":
                throw ValidationError("Unknown option '\(token)'")
            default: positionals.append(token)
            }
        }
        if modes.count + otherModes.count > 1 {
            throw ValidationError("--soft / --mixed / --hard are mutually exclusive")
        }
        return Invocation(
            mode: modes.first ?? .mixed, quiet: quiet, explicitMixed: modes.contains(.mixed),
            otherMode: otherModes.first, arguments: positionals,
            paths: end == rest.endIndex ? nil : Array(rest[(end + 1)...]))
    }

    /// Tells the commit from the paths as git does. Right before `--` there can only be a commit.
    /// Otherwise the first argument is the commit if it names a revision, which then must not be
    /// a file as well, and all others are paths.
    private static func commitAndPaths(
        _ asked: Invocation, client: GitClient
    ) async throws -> (commit: String?, paths: [String]) {
        let after = asked.paths ?? []
        guard let first = asked.arguments.first else { return (nil, after) }
        if asked.paths != nil, asked.arguments.count == 1 { return (first, after) }
        if try await client.canResolveRef(first) {
            guard !isFile(first) else { throw ambiguous(first, "both revision and filename") }
            return (first, asked.arguments.dropFirst() + after)
        }
        guard isPattern(first) || isFile(first) else {
            throw ambiguous(first, "unknown revision or path not in the working tree.")
        }
        return (nil, asked.arguments + after)
    }

    private static func isFile(_ argument: String) -> Bool {
        let url = URL(fileURLWithPath: argument, relativeTo: Shell.currentDirectory)
        // Unlike `fileExists`, this finds a link whose target is missing.
        return (try? FileManager.default.attributesOfItem(atPath: url.path)) != nil
    }

    private static func isPattern(_ argument: String) -> Bool {
        argument.hasPrefix(":") || argument.contains { "*?[".contains($0) }
    }

    private static func ambiguous(_ argument: String, _ reason: String) -> CLIError {
        CLIError.stderr(
            """
            fatal: ambiguous argument '\(argument)': \(reason)
            Use '--' to separate paths from revisions, like this:
            'git <command> [<revision>...] -- [<file>...]'
            """,
            exitCode: 128)
    }

    private static func pathError(_ error: ResetPathError) -> CLIError {
        switch error {
        case .emptyPathspec:
            CLIError.stderr(
                "fatal: empty string is not a valid pathspec. please use . instead if you meant to match all paths",
                exitCode: 128)
        case let .outsideRepository(argument, path, toplevel):
            CLIError.stderr(
                "fatal: \(argument): '\(path)' is outside repository at '\(toplevel)'",
                exitCode: 128)
        case let .cannotParseObject(target):
            CLIError.stderr("fatal: Could not parse object '\(target)'.", exitCode: 128)
        }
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
