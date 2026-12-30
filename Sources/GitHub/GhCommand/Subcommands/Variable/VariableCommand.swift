import ArgumentParser
import ShellKit
import Foundation
import GitHub
import ForgeKit

struct VariableCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "variable",
        abstract: "Manage Actions / Codespaces / Dependabot variables.",
        subcommands: [VariableList.self, VariableSet.self, VariableGet.self, VariableDelete.self]
    )
}

/// Collection path of the scopes the `GitHub` library has no calls for;
/// nil means repository Actions variables, which go through the library.
private func otherScopePath(repo: RepositoryReference, scope: String) -> String? {
    switch scope {
    case "codespaces", "dependabot": return "repos/\(repo.slug)/\(scope)/variables"
    default: return nil
    }
}

struct VariableList: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "list",
        abstract: "List repository variables."
    )
    @Option(name: [.customShort("R"), .long]) var repo: RepositoryReference?
    @Option(name: .customLong("scope"),
            help: "actions (default), codespaces, dependabot")
    var scope: String = "actions"

    func run() async throws {
        let target = try await RepositoryResolver.resolve(flag: repo)
        try await run(target: target, client: CommandContext.apiClient())
    }

    func run(target: RepositoryReference, client: APIClient) async throws {
        let variables: [ActionsVariable]
        if let path = otherScopePath(repo: target, scope: scope) {
            variables = try await client.get(path, as: ActionsVariableList.self).variables
        } else {
            variables = try await client.actionsVariables(repo: target)
        }
        if variables.isEmpty {
            Shell.print("No \(scope) variables in \(target.slug)."); return
        }
        for v in variables {
            Shell.print("\(v.name)\t\(v.value)")
        }
    }
}

struct VariableGet: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "get",
        abstract: "Print one variable's value."
    )
    @Option(name: [.customShort("R"), .long]) var repo: RepositoryReference?
    @Option(name: .customLong("scope")) var scope: String = "actions"
    @Argument(help: "Variable name.") var name: String

    func run() async throws {
        let target = try await RepositoryResolver.resolve(flag: repo)
        try await run(target: target, client: CommandContext.apiClient())
    }

    func run(target: RepositoryReference, client: APIClient) async throws {
        let v: ActionsVariable
        if let path = otherScopePath(repo: target, scope: scope) {
            v = try await client.get("\(path)/\(name)")
        } else {
            v = try await client.actionsVariable(repo: target, name: name)
        }
        Shell.print(v.value)
    }
}

struct VariableSet: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "set",
        abstract: "Set (create or update) a variable."
    )
    @Option(name: [.customShort("R"), .long]) var repo: RepositoryReference?
    @Option(name: .customLong("scope")) var scope: String = "actions"
    @Argument(help: "Variable name.") var name: String
    @Option(name: [.short, .customLong("body")],
            help: "Value (use - for stdin).")
    var value: String

    func run() async throws {
        let target = try await RepositoryResolver.resolve(flag: repo)
        try await run(target: target, client: CommandContext.apiClient())
    }

    func run(target: RepositoryReference, client: APIClient) async throws {
        let actualValue: String
        if value == "-" {
            let data = await Shell.current.stdin.readAllData()
            actualValue = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        } else {
            actualValue = value
        }
        // GitHub answers 409 when the variable already exists; only then update.
        do {
            try await create(value: actualValue, in: target, using: client)
            Shell.print("\(ANSI.green("✓")) Created variable \(name)")
        } catch APIError.http(status: 409, message: _, url: _) {
            try await update(value: actualValue, in: target, using: client)
            Shell.print("\(ANSI.green("✓")) Updated variable \(name)")
        }
    }

    private func create(
        value: String, in target: RepositoryReference, using client: APIClient
    ) async throws {
        if let path = otherScopePath(repo: target, scope: scope) {
            try await client.send(
                method: .post, path: path,
                body: ActionsVariableCreateRequest(name: name, value: value))
        } else {
            try await client.createActionsVariable(repo: target, name: name, value: value)
        }
    }

    private func update(
        value: String, in target: RepositoryReference, using client: APIClient
    ) async throws {
        if let path = otherScopePath(repo: target, scope: scope) {
            try await client.send(
                method: .patch, path: "\(path)/\(name)",
                body: ActionsVariableUpdateRequest(value: value))
        } else {
            try await client.updateActionsVariable(repo: target, name: name, value: value)
        }
    }
}

struct VariableDelete: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "delete",
        abstract: "Delete a variable."
    )
    @Option(name: [.customShort("R"), .long]) var repo: RepositoryReference?
    @Option(name: .customLong("scope")) var scope: String = "actions"
    @Argument(help: "Variable name.") var name: String

    func run() async throws {
        let target = try await RepositoryResolver.resolve(flag: repo)
        try await run(target: target, client: CommandContext.apiClient())
    }

    func run(target: RepositoryReference, client: APIClient) async throws {
        if let path = otherScopePath(repo: target, scope: scope) {
            try await client.delete("\(path)/\(name)")
        } else {
            try await client.deleteActionsVariable(repo: target, name: name)
        }
        Shell.print("\(ANSI.green("✓")) Deleted variable \(name)")
    }
}
