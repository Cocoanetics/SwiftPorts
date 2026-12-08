#if !os(Android)
import ArgumentParser
import Testing
@testable import GitCommand

extension GitCommandParsingTests {
    @Test("init: quiet defaults to false")
    func initQuietDefault() throws {
        let parsed = try GitCommand.parseAsRoot(["init"])
        let cmd = try #require(parsed as? GitInit)
        #expect(!cmd.quiet)
    }

    @Test("init: -q / --quiet", arguments: ["-q", "--quiet"])
    func initQuiet(flag: String) throws {
        let parsed = try GitCommand.parseAsRoot(["init", flag, "--bare", "-b", "main", "repo"])
        let cmd = try #require(parsed as? GitInit)
        #expect(cmd.quiet)
        #expect(cmd.bare)
        #expect(cmd.initialBranch == "main")
        #expect(cmd.directory == "repo")
    }
}
#endif
