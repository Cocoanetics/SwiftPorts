import Foundation

/// The bits of Go's `path/filepath` and `os` error text gh's attestation
/// messages show.
enum GoPath {
    /// `filepath.Clean`: shortest lexically equivalent path — repeated
    /// separators collapsed, `.` dropped, `..` resolved where possible.
    static func clean(_ path: String) -> String {
        guard !path.isEmpty else { return "." }
        let rooted = path.hasPrefix("/")
        var parts: [Substring] = []
        for part in path.split(separator: "/", omittingEmptySubsequences: true) {
            switch part {
            case ".":
                continue
            case "..":
                if let last = parts.last, last != ".." {
                    parts.removeLast()
                } else if !rooted {
                    parts.append(part)
                }
            default:
                parts.append(part)
            }
        }
        let joined = parts.joined(separator: "/")
        if rooted { return "/" + joined }
        return joined.isEmpty ? "." : joined
    }

    /// `filepath.Ext`: the suffix from the last `.` of the last element.
    static func ext(_ path: String) -> String {
        let name = path.split(separator: "/", omittingEmptySubsequences: false).last.map(String.init) ?? path
        guard let dot = name.lastIndex(of: ".") else { return "" }
        return String(name[dot...])
    }

    /// The lowercase errno text Go prints for a failed open.
    static func openError(_ path: String) -> String {
        if FileManager.default.fileExists(atPath: path) { return "permission denied" }
        return "no such file or directory"
    }

    /// The errno text for a failed read.
    static func readError(_ path: String) -> String {
        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory), isDirectory.boolValue {
            return "is a directory"
        }
        return "input/output error"
    }
}
