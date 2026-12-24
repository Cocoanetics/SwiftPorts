#if os(macOS) || os(Linux)
import Foundation

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// `/usr/bin/ssh-add -T <public key file>` against an agent, a client in another process:
/// `ssh-add.c`'s `test_key` sends one `SSH_AGENTC_SIGN_REQUEST` for that key and checks the
/// signature, exiting 0 when both work and 1 when the agent answers `SSH_AGENT_FAILURE`. The
/// exit is awaited without holding a thread, so several can run at once.
final class SSHAddKeyTest {
    let pid: pid_t
    private let exits: AsyncStream<Int32>
    private let standardError: Pipe

    init(publicKeyFile: URL, agent: String) throws {
        let directory = publicKeyFile.deletingLastPathComponent()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh-add")
        process.arguments = ["-T", publicKeyFile.path]
        process.currentDirectoryURL = directory
        process.environment = ["PATH": "/usr/bin:/bin", "HOME": directory.path, "SSH_AUTH_SOCK": agent]
        let standardError = Pipe()
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = standardError
        let (exits, exited) = AsyncStream.makeStream(of: Int32.self)
        process.terminationHandler = { process in
            exited.yield(process.terminationStatus)
            exited.finish()
        }
        try process.run()
        self.pid = process.processIdentifier
        self.exits = exits
        self.standardError = standardError
    }

    /// The exit status, once `ssh-add` has exited; nil when the test's time limit comes first.
    func exitStatus() async -> Int32? {
        for await status in exits {
            return status
        }
        return nil
    }

    /// What `ssh-add` wrote to stderr; ask once it has exited or its agent has stopped.
    var errors: String {
        String(decoding: standardError.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    }
}
#endif
