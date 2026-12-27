import Foundation
import ShellKit
import SwiftPortsTestSupport
import Testing
@testable import GitCommand

@Suite("git -C directory error wording")
struct GitCommandInvocationDirectoryErrorTests {
    @Test("missing paths and files preserve CRT error text and status")
    func directoryErrors() async throws {
        let scratch = ScopedTemporaryDirectory(name: "InvocationDirectoryErrors")
        let file = scratch.url.appendingPathComponent("file")
        try Data().write(to: file)
        let shell = Shell(environment: Environment(workingDirectory: scratch.url.path))
        #if os(Windows)
        let fileReason = "Invalid argument"
        #else
        let fileReason = "Not a directory"
        #endif
        for (operand, reason) in [("missing", "No such file or directory"), ("file", fileReason)] {
            do {
                _ = try await shell.withCurrent {
                    try await GitCommand.withInvocation(["-C", operand, "status"]) { _ in
                        Issue.record("a non-directory must fail before running the command")
                    }
                }
                Issue.record("expected git -C to fail")
            } catch let error as CLIError {
                #expect(error.exitCode == 128)
                #expect(error.lines == ["fatal: cannot change to '\(operand)': \(reason)"])
            }
        }
    }
}
