import Foundation
import CGitKit
import GitKit

/// Failures raised while preparing a per-path `git reset` invocation.
package enum ResetPathError: Error, Equatable, Sendable {
    case emptyPathspec
    case outsideRepository(argument: String, path: String, toplevel: String)
    case cannotParseObject(String)
}

/// Reset pathspecs are rooted at the invocation directory, except for `top` magic.
/// libgit2 handles the wildcard matching; Git's magic and repository-bounds checks
/// are applied before compiling the pattern.
package final class ResetPathspec {
    private enum Matcher {
        case all
        case none
        case literal(pattern: String, ignoreCase: Bool)
        case glob(compiled: OpaquePointer, flags: UInt32)
    }

    package let excluded: Bool
    private let matcher: Matcher

    package init(_ argument: String, prefix: String, toplevel: String) throws {
        guard !argument.isEmpty else { throw ResetPathError.emptyPathspec }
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
        let fromTop = magic.contains("top") || magic.contains("/")
        let literal = magic.contains("literal")
        let ignoreCase = magic.contains("icase")

        let normalized = fromTop
            ? pattern
            : try Self.normalize(pattern, argument: argument, prefix: prefix, toplevel: toplevel)

        // An empty normalized pattern (e.g. `.`, `:/`, `:(literal).` at root, `..` from `sub/`)
        // matches every path in the repository, even when `literal` is set.
        if normalized.isEmpty {
            matcher = .all
            return
        }
        // Handle `:(literal)` directly so libgit2 does not treat `*` or `.` as match-all.
        if literal {
            matcher = .literal(pattern: normalized, ignoreCase: ignoreCase)
            return
        }
        // Git does not normalize `.` under `:(top)` (unlike libgit2's `git_pathspec_new`).
        if fromTop, normalized == "." || normalized == "./" {
            matcher = .none
            return
        }

        var options: UInt32 = 0
        if ignoreCase { options |= UInt32(GIT_PATHSPEC_IGNORE_CASE.rawValue) }
        var result: OpaquePointer?
        let code = normalized.withCString { cString in
            var pointer: UnsafeMutablePointer<CChar>? = UnsafeMutablePointer(mutating: cString)
            return withUnsafeMutablePointer(to: &pointer) { strings in
                var array = git_strarray(strings: strings, count: 1)
                return git_pathspec_new(&result, &array)
            }
        }
        guard code == 0, let compiled = result else {
            throw Libgit2Error(code: code, klass: 0, message: "invalid reset pathspec")
        }
        matcher = .glob(compiled: compiled, flags: options)
    }

    deinit {
        if case let .glob(compiled, _) = matcher {
            git_pathspec_free(compiled)
        }
    }

    package func matches(_ path: String) -> Bool {
        switch matcher {
        case .all:
            return true
        case .none:
            return false
        case let .literal(pattern, ignoreCase):
            if ignoreCase {
                let candidate = path.lowercased(), target = pattern.lowercased()
                return candidate == target || candidate.hasPrefix(target + "/")
            }
            return path == pattern || path.hasPrefix(pattern + "/")
        case let .glob(compiled, flags):
            return git_pathspec_matches_path(compiled, flags, path) != 0
        }
    }

    private static func normalize(
        _ path: String, argument: String, prefix: String, toplevel: String
    ) throws -> String {
        if isAbsolutePath(path) {
            let base = URL(fileURLWithPath: toplevel).resolvingSymlinksInPath().path
            let components = URL(fileURLWithPath: path).standardizedFileURL.pathComponents
            var ancestor = URL(fileURLWithPath: components[0], isDirectory: true)
            // Resolve aliases only up to the repository root (e.g. /var -> /private/var).
            // The remaining components name index entries: following a tracked symlink
            // there could select another file, or the entire repository for a link to `.`.
            for (index, component) in components.enumerated() {
                if index > 0 { ancestor.appendPathComponent(component) }
                if ancestor.resolvingSymlinksInPath().path == base {
                    return components.dropFirst(index + 1).joined(separator: "/")
                }
            }
            throw ResetPathError.outsideRepository(argument: argument, path: path, toplevel: toplevel)
        }

        // Normalize dot components without interpreting wildcard characters.
        var components = prefix.split(separator: "/").map(String.init)
        for component in path.split(separator: "/") {
            if component == "." { continue }
            if component == ".." {
                guard !components.isEmpty else {
                    throw ResetPathError.outsideRepository(argument: argument, path: path, toplevel: toplevel)
                }
                components.removeLast()
            } else {
                components.append(String(component))
            }
        }
        return components.joined(separator: "/")
    }

    private static func isAbsolutePath(_ path: String) -> Bool {
        #if os(Windows)
        if path.hasPrefix("/") || path.hasPrefix("\\") { return true }
        if path.count >= 2 {
            let second = path[path.index(after: path.startIndex)]
            if second == ":", path.first?.isLetter == true { return true }
        }
        return false
        #else
        return path.hasPrefix("/")
        #endif
    }
}
