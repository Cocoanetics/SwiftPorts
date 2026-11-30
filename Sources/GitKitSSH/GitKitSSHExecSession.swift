@_spi(GitKitSSH) import SSHKit

/// ``GitKitSSHSession`` over SSHKit: one `SSHClient` connection running one exec channel.
final class GitKitSSHExecSession: GitKitSSHSession, @unchecked Sendable {
    private let client: SSHClient
    private let exec: SSHExecChannel

    init(client: SSHClient, exec: SSHExecChannel) {
        self.client = client
        self.exec = exec
    }

    var stdout: AsyncStream<[UInt8]> { exec.stdout }
    var stderr: AsyncStream<[UInt8]> { exec.stderr }

    func write(_ bytes: [UInt8]) async throws {
        try await exec.write(bytes)
    }

    var exitStatus: Int32 {
        get async throws { try await exec.exitStatus }
    }

    func abort() {
        client.abort()
    }

    func close() {
        try? client.closeSynchronously()
    }
}
