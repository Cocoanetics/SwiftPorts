import Foundation
import ShellKit
import SwiftGit
import CGitKit

extension Reset {
    static func sourceResolves(_ spec: String, paths: Bool, client: GitClient) async throws -> Bool {
        guard let object = try? await client.objectMetadata(of: spec) else { return false }
        // Resolve the OID first: appending a peel operator to HEAD:sub would
        // otherwise make the operator part of the filename.
        return try await client.canResolveRef(object.sha + (paths ? "^{tree}" : "^{commit}"))
    }

    static func invocationPrefix(_ client: GitClient) async throws -> String {
        guard let root = try await client.toplevel() else { return "" }
        let base = URL(fileURLWithPath: root).resolvingSymlinksInPath().path
        let cwd = client.workingDirectory.resolvingSymlinksInPath().path
        return cwd == base ? "" : String(cwd.dropFirst(base.count + 1)) + "/"
    }

    /// Copy selected tree entries directly: git_reset_default requires a commit,
    /// whereas Git's path form also accepts a raw tree (including HEAD:sub).
    static func resetPaths(_ paths: [String], from target: String, client: GitClient) async throws {
        let prefix = try await invocationPrefix(client)
        let specs = try paths.map { try ResetPathspec($0, prefix: prefix) }
        let included = specs.filter { !$0.excluded }
        guard let directory = try await client.gitDir() else { return }
        let source = try await client.objectMetadata(of: target)
        let gitDirectory = URL(fileURLWithPath: directory, relativeTo: client.workingDirectory)
        try await Shell.authorize(gitDirectory)
        try await Shell.authorize(gitDirectory.appendingPathComponent("index"))
        var repo: OpaquePointer?
        try checkReset(git_repository_open(&repo, gitDirectory.path))
        defer { git_repository_free(repo) }
        var object: OpaquePointer?
        try checkReset(git_revparse_single(&object, repo, source.sha))
        defer { git_object_free(object) }
        var tree: OpaquePointer?
        try checkReset(git_object_peel(&tree, object, GIT_OBJECT_TREE))
        defer { git_tree_free(tree) }
        var index: OpaquePointer?
        try checkReset(git_repository_index(&index, repo))
        defer { git_index_free(index) }
        var diff: OpaquePointer?
        try checkReset(git_diff_tree_to_index(&diff, repo, tree, index, nil))
        defer { git_diff_free(diff) }
        for position in 0..<git_diff_num_deltas(diff) {
            guard let delta = git_diff_get_delta(diff, position)?.pointee,
                  let name = delta.old_file.path else { continue }
            let path = String(cString: name)
            // With exclusions alone Git supplies an implicit match-all rooted
            // at the repository, even when invoked in a subdirectory.
            let selected = included.isEmpty || included.contains { $0.matches(path) }
            guard selected, !specs.contains(where: { $0.excluded && $0.matches(path) }) else { continue }
            // Remove conflict stages too; reset installs a stage-zero entry.
            let removed = git_index_remove_bypath(index, name)
            if removed != GIT_ENOTFOUND.rawValue { try checkReset(removed) }
            if delta.old_file.mode != 0 {
                var entry = git_index_entry()
                entry.id = delta.old_file.id
                entry.mode = UInt32(delta.old_file.mode)
                entry.path = name
                try checkReset(git_index_add(index, &entry))
            }
        }
        try checkReset(git_index_write(index))
    }

    private static func checkReset(_ code: Int32) throws {
        guard code < 0 else { return }
        let message = git_error_last()?.pointee.message.map { String(cString: $0) } ?? "reset failed"
        throw Libgit2Error(code: code, klass: 0, message: message)
    }
}
