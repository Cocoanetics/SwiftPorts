import Foundation
import CGitKit
import GitKit

// Sandbox-aware delegation onto the pure `Repository` reset operations
// (`GitKit/Repository+Reset.swift`).
extension GitClient {

    /// Reset HEAD (and optionally the index + working tree) to `target` —
    /// `git reset [--soft|--mixed|--hard] [<commit>]`.
    @discardableResult
    public func reset(
        to target: String = "HEAD",
        mode: ResetMode = .mixed
    ) async throws -> ResetOutcome {
        try await withRepository { try $0.reset(to: target, mode: mode) }
    }

    /// Per-pathspec reset (`git reset HEAD <paths>`): copy the listed
    /// entries from `target`'s tree into the index.
    @discardableResult
    public func reset(paths: [String], from target: String = "HEAD") async throws -> ResetOutcome {
        try await withRepository { try $0.reset(paths: paths, from: target) }
    }

    /// Copy selected entries from `target`'s tree into the index (`git reset [<tree-ish>] [--] <paths>`).
    /// Unlike `git_reset_default`, accepts raw trees (including `HEAD:sub`), interprets pathspecs
    /// relative to `workingDirectory`, and keeps typechanges as single deltas.
    package func resetPaths(_ paths: [String], from target: String = "HEAD") async throws {
        try await withRepository { repository in
            guard let repo = Self.handle(of: repository) else {
                throw Libgit2Error(
                    code: -1, klass: Int32(GIT_ERROR_REPOSITORY.rawValue),
                    message: "cannot reach GitKit's repository handle to reset paths")
            }
            guard let rawToplevel = try repository.toplevel() else { return }
            let toplevel = rawToplevel.count > 1 && rawToplevel.hasSuffix("/")
                ? String(rawToplevel.dropLast())
                : rawToplevel
            let prefix = Self.invocationPrefix(toplevel: toplevel, workingDirectory: workingDirectory)
            let specs = try paths.map { try ResetPathspec($0, prefix: prefix, toplevel: toplevel) }
            let included = specs.filter { !$0.excluded }

            var object: OpaquePointer?
            guard git_revparse_single(&object, repo, target) == 0, let object else {
                throw ResetPathError.cannotParseObject(target)
            }
            defer { git_object_free(object) }
            var tree: OpaquePointer?
            guard git_object_peel(&tree, object, GIT_OBJECT_TREE) == 0, let tree else {
                throw ResetPathError.cannotParseObject(target)
            }
            defer { git_tree_free(tree) }

            var index: OpaquePointer?
            try Self.check(git_repository_index(&index, repo))
            defer { git_index_free(index) }

            var diffOptions = git_diff_options()
            try Self.check(git_diff_options_init(&diffOptions, UInt32(GIT_DIFF_OPTIONS_VERSION)))
            // Keep regular-file <-> symlink transitions as one delta; without this flag,
            // libgit2 splits a typechange into DELETED followed by ADDED (on ignorecase=false),
            // which would restore the tree entry and immediately delete it on the next delta.
            diffOptions.flags |= UInt32(GIT_DIFF_INCLUDE_TYPECHANGE.rawValue)

            var diff: OpaquePointer?
            try Self.check(git_diff_tree_to_index(&diff, repo, tree, index, &diffOptions))
            defer { git_diff_free(diff) }

            for position in 0..<git_diff_num_deltas(diff) {
                guard let delta = git_diff_get_delta(diff, position)?.pointee,
                      let name = delta.old_file.path ?? delta.new_file.path else { continue }
                let path = String(cString: name)
                // With exclusions alone Git supplies an implicit match-all rooted
                // at the repository, even when invoked in a subdirectory.
                let selected = included.isEmpty || included.contains { $0.matches(path) }
                guard selected, !specs.contains(where: { $0.excluded && $0.matches(path) }) else { continue }
                // Remove conflict stages too; reset installs a stage-zero entry.
                let removed = git_index_remove_bypath(index, name)
                if removed != GIT_ENOTFOUND.rawValue { try Self.check(removed) }
                if delta.old_file.mode != 0 {
                    var entry = git_index_entry()
                    entry.id = delta.old_file.id
                    entry.mode = UInt32(delta.old_file.mode)
                    entry.path = name
                    try Self.check(git_index_add(index, &entry))
                }
            }
            try Self.check(git_index_write(index))
        }
    }

    /// Repository-relative prefix for `workingDirectory` under `toplevel`, ending with `/` when non-empty.
    package static func invocationPrefix(toplevel: String, workingDirectory: URL) -> String {
        let base = URL(fileURLWithPath: toplevel).resolvingSymlinksInPath().path
        let cwd = workingDirectory.resolvingSymlinksInPath().path
        guard cwd != base else { return "" }
        let basePrefix = base.hasSuffix("/") ? base : base + "/"
        guard cwd.hasPrefix(basePrefix) else { return "" }
        let relative = String(cwd.dropFirst(basePrefix.count))
        return relative.isEmpty ? "" : relative + "/"
    }

    /// The lines of git's "Unstaged changes after reset:" list, in index order.
    ///
    /// Like git's `refresh_index`, this looks only at the paths in the index: an unmerged path
    /// is `U`, one added with `--intent-to-add` is `A`, and a submodule is listed only if its
    /// HEAD is another commit than the recorded one. A file moved in the work tree is its old
    /// path deleted; the new path is untracked and stays off the list.
    package func unstagedAfterReset() async throws -> [(letter: Character, path: String)] {
        var changed: [String: Character] = [:]
        for entry in try await status().unstagedEntries {
            if entry.workdirState == .renamed, let oldPath = entry.oldPath {
                changed[oldPath] = "D"
            } else {
                changed[entry.path] = entry.workdirState.letter
            }
        }
        return try await withRepository { [changed] repository in
            guard let repo = Self.handle(of: repository) else {
                throw Libgit2Error(
                    code: -1, klass: Int32(GIT_ERROR_REPOSITORY.rawValue),
                    message: "cannot reach GitKit's repository handle to list unstaged changes")
            }
            var index: OpaquePointer?
            try Self.check(git_repository_index(&index, repo))
            defer { git_index_free(index) }
            var lines: [(letter: Character, path: String)] = []
            for position in 0..<git_index_entrycount(index) {
                guard let entry = git_index_get_byindex(index, position)?.pointee,
                      let name = entry.path else { continue }
                let path = String(cString: name)
                if let letter = Self.unstagedLetter(entry, path: path, status: changed[path], repo: repo),
                   lines.last?.path != path {
                    lines.append((letter, path))
                }
            }
            return lines
        }
    }

    /// The letter for one index entry, or nil if the work tree has the same.
    private static func unstagedLetter(
        _ entry: git_index_entry, path: String, status: Character?, repo: OpaquePointer
    ) -> Character? {
        let stage = entry.flags & 0x3000, intentToAdd: UInt16 = 1 << 13
        if stage != 0 { return "U" }
        if entry.flags_extended & intentToAdd != 0 {
            let exists = DiffIndexStat.worktreePath(repo, path).flatMap(DiffIndexWorktree.fileStat) != nil
            return exists ? "A" : "D"
        }
        // libgit2 also calls a submodule modified for an edited or untracked file inside it, and
        // leaves out one that `submodule.<name>.ignore` names.
        let isGitlink = entry.mode == 0o160000
        guard isGitlink, status == nil || status == "M" else { return status }
        let assumeUnchanged = entry.flags & 0x8000 != 0
        if assumeUnchanged || entry.flags_extended & DiffIndexStat.skipWorktree != 0 { return nil }
        var submodule: OpaquePointer?
        defer { git_submodule_free(submodule) }
        // A submodule that isn't checked out has no HEAD, and git takes it for unchanged.
        guard git_submodule_lookup(&submodule, repo, path) == 0,
              let head = git_submodule_wd_id(submodule)?.pointee else { return nil }
        return DiffIndexStat.oidEqual(head, entry.id) ? nil : "M"
    }
}
