// The system `git` and `git-lfs` as the oracle the LFS suites compare
// against, run in an isolated HOME / XDG / global config
// (`IsolatedLFSHost`) so a developer's own `lfs.*` or filter settings
// can't reach a test.
#if os(macOS) || os(Linux)
import Foundation
import SwiftPortsTestSupport

struct LFSOracle: Sendable {
    /// The isolated configuration both the oracle and ours run under.
    let host = IsolatedLFSHost()

    var root: URL { host.root }
    var variables: [String: String] { host.variables }

    /// Whether `git lfs version` runs; the oracle suites are skipped otherwise.
    static let isAvailable: Bool = {
        (try? LFSOracle().run(["lfs", "version"], in: TestTemporaryDirectory.root).status) == 0
    }()

    /// Whether the exact reference release used by the raw env oracle runs.
    static let isVersion371Available: Bool = {
        guard let result = try? LFSOracle().run(
            ["lfs", "version"], in: TestTemporaryDirectory.root), result.status == 0 else { return false }
        let output = String(decoding: result.out, as: UTF8.self)
        return output.split(whereSeparator: { $0.isWhitespace }).first == "git-lfs/3.7.1"
    }()

    /// `git <args>` in `dir`, with `input` on stdin and `extra` added to the
    /// environment: its stdout bytes, stderr text and exit status.
    @discardableResult
    func run(
        _ args: [String], in dir: URL, input: Data? = nil, environment extra: [String: String] = [:]
    ) throws -> (out: Data, err: String, status: Int32) {
        try LFSOracleProcess.run(process(args, in: dir, environment: extra), input: input, directory: root)
    }

    /// `git <args>` in `dir` with stdout on a pseudo-terminal `columns` wide:
    /// what the terminal received, and the exit status.
    func runInTerminal(
        _ args: [String], in dir: URL, columns: Int, environment extra: [String: String] = [:]
    ) throws -> (out: Data, status: Int32) {
        try LFSOracleProcess.runInTerminal(process(args, in: dir, environment: extra), columns: columns)
    }

    private func process(_ args: [String], in dir: URL, environment extra: [String: String]) -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["git"] + args
        process.currentDirectoryURL = dir
        let inherited = ProcessInfo.processInfo.environment.filter { name, _ in
            name != "GIT_CONFIG_COUNT" && name != "GIT_CONFIG_PARAMETERS"
                && !name.hasPrefix("GIT_CONFIG_KEY_") && !name.hasPrefix("GIT_CONFIG_VALUE_")
                && !name.hasPrefix("GIT_LFS_")
        }
        process.environment = inherited.merging(variables) { _, new in new }.merging(extra) { _, new in new }
        return process
    }

    /// `git <args>` that must succeed; its stdout, trimmed.
    @discardableResult
    func git(_ args: [String], in dir: URL) throws -> String {
        let result = try run(args, in: dir)
        guard result.status == 0 else {
            throw LFSOracleFailure(description: "git \(args.joined(separator: " ")): \(result.err)")
        }
        return String(decoding: result.out, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// `git lfs env`'s `Key=Value` lines in `dir`.
    func lfsEnvironment(in dir: URL) throws -> [String: String] {
        var values: [String: String] = [:]
        for line in try git(["lfs", "env"], in: dir).split(separator: "\n") {
            guard let equals = line.firstIndex(of: "=") else { continue }
            values[String(line[..<equals])] = String(line[line.index(after: equals)...])
        }
        return values
    }

    /// A fresh directory under the oracle's root.
    func makeDirectory(_ name: String) throws -> URL {
        let directory = root.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }
}

#endif
