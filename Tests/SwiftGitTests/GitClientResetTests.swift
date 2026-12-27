// Integration tests that fork the system `git` via `Process` for parity
// checks. Windows has no `/usr/bin/env`, and the swift-android-action's
// MSVC clang doesn't see a stable `git.exe` path either, so gate the
// whole suite to non-Windows. Apple/Linux still cover the integration
// surface; Windows-side logic is covered by the unit-shape tests in
// `GitCommandTests` and `GitLabTests`.
#if os(macOS) || os(Linux)
import Foundation
import Testing
import SwiftPortsTestSupport
import ForgeKit
import ShellKit
@testable import SwiftGit

@Suite("GitClient.reset")
struct GitClientResetTests {

    private func makeRepoTwoCommits() throws -> URL {
        let dir = TestTemporaryDirectory.root
            .appendingPathComponent("ResetTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try runGit(["init", "-b", "main"], in: dir)
        try runGit(["config", "user.email", "t@e.com"], in: dir)
        try runGit(["config", "user.name", "T"], in: dir)
        try Data("1\n".utf8).write(to: dir.appendingPathComponent("a.txt"))
        try runGit(["add", "."], in: dir)
        try runGit(["commit", "-m", "init"], in: dir)
        try Data("2\n".utf8).write(to: dir.appendingPathComponent("b.txt"))
        try runGit(["add", "."], in: dir)
        try runGit(["commit", "-m", "second"], in: dir)
        return dir
    }

    @discardableResult
    private func runGit(_ args: [String], in dir: URL) throws -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        p.arguments = ["git"] + args
        p.currentDirectoryURL = dir
        let out = Pipe(); let err = Pipe()
        p.standardOutput = out; p.standardError = err
        try p.run()
        p.waitUntilExit()
        let outStr = String(decoding: (try? out.fileHandleForReading.readToEnd()) ?? Data(),
                            as: UTF8.self)
        if p.terminationStatus != 0 {
            let errStr = String(decoding: (try? err.fileHandleForReading.readToEnd()) ?? Data(),
                                as: UTF8.self)
            throw Failure("git \(args.joined(separator: " ")) failed: \(errStr)")
        }
        return outStr
    }

    private struct Failure: Error, CustomStringConvertible {
        let message: String; init(_ m: String) { self.message = m }
        var description: String { message }
    }

    @Test("--soft moves HEAD only; index keeps the rolled-back files staged")
    func resetSoftKeepsIndex() async throws {
        let dir = try makeRepoTwoCommits()
        defer { try? FileManager.default.removeItem(at: dir) }
        let initialHEAD = try runGit(["rev-parse", "HEAD"], in: dir)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        _ = try await SwiftGit.GitClient(workingDirectory: dir)
            .reset(to: "HEAD~1", mode: .soft)

        // HEAD moved.
        let newHEAD = try runGit(["rev-parse", "HEAD"], in: dir)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(newHEAD != initialHEAD)

        // b.txt should be staged (was committed in the rolled-back
        // commit; --soft keeps it in the index).
        let staged = try runGit(["diff", "--cached", "--name-only"], in: dir)
            .split(separator: "\n").map(String.init)
        #expect(staged == ["b.txt"])
    }

    @Test("--mixed (default) moves HEAD + clears index but keeps workdir")
    func resetMixedClearsIndex() async throws {
        let dir = try makeRepoTwoCommits()
        defer { try? FileManager.default.removeItem(at: dir) }
        _ = try await SwiftGit.GitClient(workingDirectory: dir)
            .reset(to: "HEAD~1", mode: .mixed)

        let staged = try runGit(["diff", "--cached", "--name-only"], in: dir)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(staged.isEmpty)
        // b.txt still on disk (workdir untouched).
        #expect(FileManager.default.fileExists(atPath:
            dir.appendingPathComponent("b.txt").path))
    }

    @Test("--hard resets workdir too")
    func resetHardClearsWorkdir() async throws {
        let dir = try makeRepoTwoCommits()
        defer { try? FileManager.default.removeItem(at: dir) }
        let outcome = try await SwiftGit.GitClient(workingDirectory: dir)
            .reset(to: "HEAD~1", mode: .hard)

        // b.txt should be GONE — --hard nukes it.
        #expect(!FileManager.default.fileExists(atPath:
            dir.appendingPathComponent("b.txt").path))

        guard case let .wholeTree(_, _, subject, mode) = outcome else {
            Issue.record("expected wholeTree, got \(outcome)"); return
        }
        #expect(mode == .hard)
        #expect(subject == "init")
    }

    @Test("per-path reset unstages without moving HEAD")
    func resetPathUnstages() async throws {
        let dir = try makeRepoTwoCommits()
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data("modified\n".utf8).write(to: dir.appendingPathComponent("a.txt"))
        try runGit(["add", "a.txt"], in: dir)

        let beforeHEAD = try runGit(["rev-parse", "HEAD"], in: dir)
            .trimmingCharacters(in: .whitespacesAndNewlines)

        _ = try await SwiftGit.GitClient(workingDirectory: dir)
            .reset(paths: ["a.txt"], from: "HEAD")

        // HEAD didn't move.
        let afterHEAD = try runGit(["rev-parse", "HEAD"], in: dir)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(beforeHEAD == afterHEAD)

        // a.txt no longer staged, but workdir change persists.
        let staged = try runGit(["diff", "--cached", "--name-only"], in: dir)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(staged.isEmpty)
        let unstaged = try runGit(["diff", "--name-only"], in: dir)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(unstaged == "a.txt")
    }

    @Test("resetPaths runs inside withRepository: enforces sandbox includes and GIT_CONFIG_*")
    func resetPathsRespectsSandboxAndConfigOverrides() async throws {
        let root = TestTemporaryDirectory.root
            .appendingPathComponent("ResetSandbox-\(UUID().uuidString)")
            .resolvingSymlinksInPath()
        let outside = TestTemporaryDirectory.root
            .appendingPathComponent("ResetSandboxOutside-\(UUID().uuidString)")
            .resolvingSymlinksInPath()
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: outside)
        }
        let repo = root.appendingPathComponent("repo")
        let home = root.appendingPathComponent("home")
        for directory in [repo, home, outside] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        try runGit(["init", "-b", "main"], in: repo)
        try runGit(["config", "user.email", "t@e.com"], in: repo)
        try runGit(["config", "user.name", "T"], in: repo)
        try Data("1\n".utf8).write(to: repo.appendingPathComponent("a.txt"))
        try runGit(["add", "a.txt"], in: repo)
        try runGit(["commit", "-m", "init"], in: repo)
        try Data("staged\n".utf8).write(to: repo.appendingPathComponent("a.txt"))
        try runGit(["add", "a.txt"], in: repo)

        let secret = outside.appendingPathComponent("secret.cfg")
        try "[x]\n\ty = secret\n".write(to: secret, atomically: true, encoding: .utf8)

        // 1. GIT_CONFIG_COUNT include outside sandbox must be denied (a direct git_repository_open ignores it).
        let envCountShell = Shell(
            environment: Environment(
                variables: [
                    "HOME": home.path,
                    "GIT_CONFIG_NOSYSTEM": "1",
                    "GIT_CONFIG_COUNT": "1",
                    "GIT_CONFIG_KEY_0": "include.path",
                    "GIT_CONFIG_VALUE_0": secret.path
                ],
                workingDirectory: repo.path),
            sandbox: Sandbox.rooted(at: root))
        await #expect(throws: Sandbox.Denial.self) {
            try await envCountShell.withCurrent {
                try await SwiftGit.GitClient(workingDirectory: repo).resetPaths(["a.txt"], from: "HEAD")
            }
        }
        #expect(try runGit(["diff", "--cached", "--name-only"], in: repo)
            .trimmingCharacters(in: .whitespacesAndNewlines) == "a.txt")

        // 2. Malformed GIT_CONFIG_GLOBAL must fail (a direct git_repository_open ignores GIT_CONFIG_GLOBAL).
        let broken = root.appendingPathComponent("broken.cfg")
        try "[broken\n".write(to: broken, atomically: true, encoding: .utf8)
        let brokenShell = Shell(
            environment: Environment(
                variables: [
                    "HOME": home.path,
                    "GIT_CONFIG_NOSYSTEM": "1",
                    "GIT_CONFIG_GLOBAL": broken.path
                ],
                workingDirectory: repo.path),
            sandbox: Sandbox.rooted(at: root))
        await #expect(throws: (any Error).self) {
            try await brokenShell.withCurrent {
                try await SwiftGit.GitClient(workingDirectory: repo).resetPaths(["a.txt"], from: "HEAD")
            }
        }
        #expect(try runGit(["diff", "--cached", "--name-only"], in: repo)
            .trimmingCharacters(in: .whitespacesAndNewlines) == "a.txt")

        // 3. Local .git/config include outside sandbox must be denied by ConfigIncludeGate.
        try runGit(["config", "include.path", secret.path], in: repo)
        let localIncludeShell = Shell(
            environment: Environment(
                variables: ["HOME": home.path, "GIT_CONFIG_NOSYSTEM": "1"],
                workingDirectory: repo.path),
            sandbox: Sandbox.rooted(at: root))
        await #expect(throws: Sandbox.Denial.self) {
            try await localIncludeShell.withCurrent {
                try await SwiftGit.GitClient(workingDirectory: repo).resetPaths(["a.txt"], from: "HEAD")
            }
        }
        #expect(try runGit(["diff", "--cached", "--name-only"], in: repo)
            .trimmingCharacters(in: .whitespacesAndNewlines) == "a.txt")
    }

    @Test("invocationPrefix handles root toplevel and directories outside toplevel safely")
    func invocationPrefixEdgeCases() {
        #expect(SwiftGit.GitClient.invocationPrefix(
            toplevel: "/", workingDirectory: URL(fileURLWithPath: "/")) == "")
        #expect(SwiftGit.GitClient.invocationPrefix(
            toplevel: "/", workingDirectory: URL(fileURLWithPath: "/sub/dir")) == "sub/dir/")
        #expect(SwiftGit.GitClient.invocationPrefix(
            toplevel: "/repo", workingDirectory: URL(fileURLWithPath: "/repo2")) == "")
        #expect(SwiftGit.GitClient.invocationPrefix(
            toplevel: "/repo", workingDirectory: URL(fileURLWithPath: "/other")) == "")
    }
}
#endif
