import Foundation
import CGitKit
import GitKit

/// Reset pathspecs are rooted at the invocation directory, except for `top` magic.
/// libgit2 handles the wildcard matching; Git's magic is parsed before compiling it.
final class ResetPathspec {
    let excluded: Bool
    private let compiled: OpaquePointer?
    private let flags: UInt32

    init(_ argument: String, prefix: String) throws {
        var pattern = argument
        var magic: [String] = []
        if pattern.hasPrefix(":("), let end = pattern.firstIndex(of: ")") {
            magic = pattern[pattern.index(pattern.startIndex, offsetBy: 2)..<end]
                .split(separator: ",").map(String.init)
            pattern = String(pattern[pattern.index(after: end)...])
        } else if pattern.hasPrefix(":") {
            pattern.removeFirst()
            while let first = pattern.first, "/!^".contains(first) {
                magic.append(first == "/" ? "top" : "exclude")
                pattern.removeFirst()
            }
            if pattern.hasPrefix(":") { pattern.removeFirst() }
        }
        excluded = magic.contains("exclude") || magic.contains("!") || magic.contains("^")
        var options: UInt32 = 0
        if magic.contains("literal") { options |= UInt32(GIT_PATHSPEC_NO_GLOB.rawValue) }
        if magic.contains("icase") { options |= UInt32(GIT_PATHSPEC_IGNORE_CASE.rawValue) }
        flags = options
        let base = magic.contains("top") || magic.contains("/") ? "" : prefix
        // Normalize dot components without interpreting wildcard characters.
        var components: [String] = []
        for component in (base + pattern).split(separator: "/") {
            if component == "." { continue }
            if component == ".." { if !components.isEmpty { components.removeLast() } } else {
                components.append(String(component))
            }
        }
        pattern = components.joined(separator: "/")
        if pattern.isEmpty { pattern = "*" }
        let copy = strdup(pattern)
        defer { free(copy) }
        var pointer = copy
        var result: OpaquePointer?
        let code = withUnsafeMutablePointer(to: &pointer) {
            var array = git_strarray(strings: $0, count: 1)
            return git_pathspec_new(&result, &array)
        }
        guard code == 0 else {
            throw Libgit2Error(code: code, klass: 0, message: "invalid reset pathspec")
        }
        compiled = result
    }

    deinit { git_pathspec_free(compiled) }

    func matches(_ path: String) -> Bool {
        git_pathspec_matches_path(compiled, flags, path) != 0
    }
}
