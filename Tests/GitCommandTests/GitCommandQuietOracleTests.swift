#if os(macOS) || os(Linux)
import Foundation
import Testing

@Suite("git init / commit quiet match /usr/bin/git on both entry paths")
struct GitCommandQuietOracleTests {
    @Test("quiet init and reinit are silent and initialize the repository",
          arguments: ["-q", "--quiet"], [false, true])
    func initQuietMatchesSystemGit(flag: String, bare: Bool) async throws {
        let oracle = try GitInvocationOracle(globalConfig: "[init]\n\tdefaultBranch = main\n")
        defer { oracle.cleanup() }
        let repo = oracle.root.appendingPathComponent("repo")
        let arguments = ["init", flag] + (bare ? ["--bare"] : []) + [repo.path]
        let expected = try await oracle.reference(arguments, in: oracle.root)
        #expect(expected == GitInvocationOracle.Output(stdout: "", stderr: "", status: 0))
        try await verifyRepository(oracle, at: repo, bare: bare)
        let reinitialized = try await oracle.reference(arguments, in: oracle.root)
        #expect(reinitialized == expected)

        for entry in GitInvocationOracle.Entry.allCases {
            try FileManager.default.removeItem(at: repo)
            let actual = try await oracle.port(entry, arguments, in: oracle.root)
            #expect(actual == expected, "\(entry): \(actual)")
            // Avoid hiding a rejected option behind a later repository lookup failure.
            if actual.status == 0 {
                try await verifyRepository(oracle, at: repo, bare: bare)
                let reinit = try await oracle.port(entry, arguments, in: oracle.root)
                #expect(reinit == reinitialized, "\(entry): \(reinit)")
                try await verifyRepository(oracle, at: repo, bare: bare)
            } else {
                try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
            }
        }
    }

    @Test("quiet commit is silent and creates the staged commit", arguments: ["-q", "--quiet"])
    func commitQuietMatchesSystemGit(flag: String) async throws {
        let oracle = try GitInvocationOracle(globalConfig:
            "[user]\n\tname = Fixture\n\temail = fixture@example.com\n[commit]\n\tgpgSign = false\n")
        defer { oracle.cleanup() }
        let repo = oracle.root.appendingPathComponent("repo")
        let arguments = ["commit", flag, "-m", "quiet commit"]
        var expected: GitInvocationOracle.Output?
        // Recreate the same unborn repository and staged content for each entry.
        for entry in [nil] + GitInvocationOracle.Entry.allCases.map(Optional.some) {
            let initialized = try await oracle.reference(["init", "-q", "-b", "main", repo.path], in: oracle.root)
            try #require(initialized.status == 0, "\(initialized)")
            try Data("quiet content\n".utf8).write(to: repo.appendingPathComponent("file.txt"))
            let staged = try await oracle.reference(["add", "file.txt"], in: repo)
            try #require(staged.status == 0, "\(staged)")
            let actual: GitInvocationOracle.Output
            if let entry {
                actual = try await oracle.port(entry, arguments, in: repo)
                #expect(actual == expected, "\(entry): \(actual)")
            } else {
                actual = try await oracle.reference(arguments, in: repo)
                expected = actual
                #expect(actual == GitInvocationOracle.Output(stdout: "", stderr: "", status: 0))
            }
            let log = try await oracle.reference(["log", "--format=%s"], in: repo)
            #expect(log == GitInvocationOracle.Output(stdout: "quiet commit\n", stderr: "", status: 0))
            let content = try await oracle.reference(["show", "HEAD:file.txt"], in: repo)
            #expect(content == GitInvocationOracle.Output(stdout: "quiet content\n", stderr: "", status: 0))
            try FileManager.default.removeItem(at: repo)
        }
    }

    @Test("quiet init preserves failures on stderr", arguments: ["-q", "--quiet"])
    func initQuietFailures(flag: String) async throws {
        let oracle = try GitInvocationOracle()
        defer { oracle.cleanup() }
        let file = oracle.root.appendingPathComponent("file")
        try Data("occupied\n".utf8).write(to: file)
        for target in [file.path, file.appendingPathComponent("child").path] {
            let expected = try await oracle.reference(["init", flag, target], in: oracle.root)
            #expect(expected.status != 0)
            #expect(expected.stdout.isEmpty)
            #expect(!expected.stderr.isEmpty)
            for entry in GitInvocationOracle.Entry.allCases {
                let normal = try await oracle.port(entry, ["init", target], in: oracle.root)
                let quiet = try await oracle.port(entry, ["init", flag, target], in: oracle.root)
                // Foundation's Linux error description includes unordered NSError userInfo fields.
                // Check the failure status and output channels across separate invocations.
                #expect(quiet.status == normal.status, "\(entry): quiet must preserve the failure status")
                #expect(quiet.stdout == normal.stdout)
                #expect(quiet.status != 0)
                #expect(quiet.stdout.isEmpty)
                #expect(!normal.stderr.isEmpty)
                #expect(!quiet.stderr.isEmpty)
            }
        }
    }

    @Test("nonquiet init still prints the success message")
    func initNonquiet() async throws {
        let oracle = try GitInvocationOracle()
        defer { oracle.cleanup() }
        let repo = oracle.root.appendingPathComponent("repo")
        let arguments = ["init", "-b", "main", repo.path]
        let expected = try await oracle.reference(arguments, in: oracle.root)
        #expect(expected.status == 0)
        #expect(expected.stdout == "Initialized empty Git repository in \(repo.path)/.git/\n")
        #expect(expected.stderr.isEmpty)
        for entry in GitInvocationOracle.Entry.allCases {
            try FileManager.default.removeItem(at: repo)
            let actual = try await oracle.port(entry, arguments, in: oracle.root)
            #expect(actual == expected, "\(entry): \(actual)")
        }
    }

    private func verifyRepository(_ oracle: GitInvocationOracle, at repo: URL, bare: Bool) async throws {
        let kind = try await oracle.reference(["rev-parse", "--is-bare-repository"], in: repo)
        #expect(kind == GitInvocationOracle.Output(stdout: "\(bare)\n", stderr: "", status: 0))
        let branch = try await oracle.reference(["symbolic-ref", "HEAD"], in: repo)
        #expect(branch == GitInvocationOracle.Output(stdout: "refs/heads/main\n", stderr: "", status: 0))
        let gitDir = bare ? repo : repo.appendingPathComponent(".git")
        #expect(FileManager.default.fileExists(atPath: gitDir.appendingPathComponent("objects").path))
    }
}
#endif
