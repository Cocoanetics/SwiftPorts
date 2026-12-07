#if !os(Android)  // argv-parsing test; ArgumentParser trips the Android explicit-module scanner
import ArgumentParser
import Testing
@testable import GlabCommand

extension CommandParsingTests {
    @Test func ciTriggerAcceptsJobAndFlags() throws {
        let byID = try CiTrigger.parse(["224356863"])
        #expect(byID.job == "224356863")
        #expect(byID.pipelineId == nil)
        let byName = try CiTrigger.parse(["lint", "-b", "main", "-p", "42", "-R", "group/repo"])
        #expect(byName.job == "lint")
        #expect(byName.branch == "main")
        #expect(byName.pipelineId == 42)
        #expect(byName.repo?.fullPath == "group/repo")
    }
}
#endif
