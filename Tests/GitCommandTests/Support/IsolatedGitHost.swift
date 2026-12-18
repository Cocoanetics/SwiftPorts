// A per-test stand-in for the host's git configuration (#143). The embedded
// client reads config through its Shell's environment and libgit2's option
// block, and the system `git` through its process environment; both are
// pointed at disposable directories here, so a developer's own
// `pull.rebase` (or any other global/system setting) can't reach a test.
#if os(macOS) || os(Linux)
import Foundation
import ShellKit
import SwiftPortsTestSupport

struct IsolatedGitHost: Sendable {
    let home: URL
    let xdgConfigHome: URL
    let globalConfig: URL
    /// Removed when the last copy of this host goes.
    private let directory: ScopedTemporaryDirectory

    /// Makes the directories and an empty (or `config`-filled) global
    /// config under a fresh temporary root.
    init(globalConfig config: String = "") {
        directory = ScopedTemporaryDirectory(name: "GitHost-\(UUID().uuidString)")
        let root = directory.url
        home = root.appendingPathComponent("home", isDirectory: true)
        xdgConfigHome = root.appendingPathComponent("xdg", isDirectory: true)
        // libgit2 finds the global config as `$HOME/.gitconfig`; git is told the same file.
        globalConfig = home.appendingPathComponent(".gitconfig")
        try? FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: xdgConfigHome, withIntermediateDirectories: true)
        try? config.write(to: globalConfig, atomically: true, encoding: .utf8)
    }

    /// The variables that isolate git's configuration.
    var variables: [String: String] {
        ["HOME": home.path,
         "XDG_CONFIG_HOME": xdgConfigHome.path,
         "GIT_CONFIG_GLOBAL": globalConfig.path,
         "GIT_CONFIG_NOSYSTEM": "1"]
    }

    /// An embedded shell's environment: `extra` over the isolating variables.
    func environment(_ extra: [String: String] = [:], workingDirectory: String) -> Environment {
        Environment(variables: variables.merging(extra) { _, new in new }, workingDirectory: workingDirectory)
    }

    /// A sandbox that allows everything, but so libgit2 is pointed at the
    /// shell's `HOME` / `XDG_CONFIG_HOME` — `Libgit2Sandboxing` applies them
    /// only when the shell has one.
    var sandbox: Sandbox {
        let tmp = home.deletingLastPathComponent().appendingPathComponent("tmp", isDirectory: true)
        return Sandbox(
            documentsDirectory: tmp, downloadsDirectory: tmp, libraryDirectory: tmp,
            moviesDirectory: tmp, musicDirectory: tmp, picturesDirectory: tmp,
            sharedPublicDirectory: tmp, temporaryDirectory: tmp, trashDirectory: tmp,
            userDirectory: tmp, cachesDirectory: tmp, homeDirectory: home,
            authorize: { _ in })
    }

    /// Gives a system-`git` subprocess the isolating variables over the
    /// test process's own, minus the command-scope config
    /// (`GIT_CONFIG_COUNT` / `_KEY_<n>` / `_VALUE_<n>`, `GIT_CONFIG_PARAMETERS`),
    /// which outranks every config file.
    func isolate(_ process: Process) {
        let inherited = ProcessInfo.processInfo.environment.filter { name, _ in
            name != "GIT_CONFIG_COUNT" && name != "GIT_CONFIG_PARAMETERS"
                && !name.hasPrefix("GIT_CONFIG_KEY_") && !name.hasPrefix("GIT_CONFIG_VALUE_")
        }
        process.environment = inherited.merging(variables) { _, new in new }
    }
}
#endif
