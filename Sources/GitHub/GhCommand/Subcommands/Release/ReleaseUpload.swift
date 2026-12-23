import ArgumentParser
import Foundation
import ForgeKit
import GitHub
import HTTPTypes
import ShellKit

/// cli/cli v2.104.0: pkg/cmd/release/upload and release/shared/upload.go.
struct ReleaseUpload: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "upload", abstract: "Upload assets to a release.",
        discussion: """
        Append #label to a file name to set its display label.
        With --clobber, existing assets are deleted before uploading;
        a failed upload loses the original asset.
        """)

    @Option(name: [.customShort("R"), .long], help: "Repository as [HOST/]OWNER/REPO.")
    var repo: ReleaseEditRepo?

    @Argument(help: "Release tag.")
    var tag: String

    @Argument(help: "Files to upload, optionally followed by #label.")
    var files: [String] = []

    @Flag(name: .long, help: "Delete and re-upload existing assets of the same name.")
    var clobber = false

    mutating func validate() throws {
        guard !files.isEmpty else { throw ValidationError("requires at least 2 arg(s), only received 1") }
    }

    func run() async throws {
        let target = try await RepositoryResolver.resolve(flag: repo?.reference)
        let api = try await CommandContext.apiClient(host: repo?.host)
        let gql = try await CommandContext.graphQLClient(host: repo?.host)
        try await run(target: target, api: api, gql: gql)
    }

    func run(target: RepositoryReference, api: APIClient, gql: GraphQLClient) async throws {
        let assets = try await ReleaseUploadAsset.fromArguments(files)
        let release = try await ReleaseLookup.fetchRelease(tag: tag, target: target, api: api, gql: gql)
        let existing = assets.map { asset in
            release.assets.first { $0.name == Self.sanitizeFileName(asset.url.lastPathComponent) }
        }
        let duplicates = existing.compactMap { $0?.name }
        if !duplicates.isEmpty && !clobber {
            throw ValidationError("asset under the same name already exists: [\(duplicates.joined(separator: " "))]")
        }
        let uploadURL = String(release.uploadUrl.prefix { $0 != "{" })
        // Bound in-flight uploads to upstream's five workers.
        try await withThrowingTaskGroup(of: Void.self) { group in
            for (index, asset) in assets.enumerated() {
                if index >= 5 { _ = try await group.next() }
                let old = existing[index]
                group.addTask {
                    if let old { try await api.delete(old.url.absoluteString) }
                    var url = URLComponents(string: uploadURL)
                    var query = url?.queryItems ?? []
                    query.removeAll { $0.name == "name" || $0.name == "label" }
                    query += [URLQueryItem(name: "name", value: asset.url.lastPathComponent),
                              URLQueryItem(name: "label", value: asset.label)]
                    url?.queryItems = query
                    guard let path = url?.url?.absoluteString else {
                        throw ValidationError("Invalid release upload URL")
                    }
                    let data = try Data(contentsOf: asset.url)
                    for attempt in 0...3 {
                        do {
                            _ = try await api.raw(method: .post, path: path, body: data,
                                                  extraHeaders: [.contentType: asset.contentType,
                                                                 .contentLength: String(data.count)])
                            break
                        } catch {
                            let retryable: Bool
                            switch error {
                            case APIError.transport: retryable = true
                            case APIError.http(let status, _, _): retryable = status >= 500
                            default: retryable = false
                            }
                            guard retryable, attempt < 3 else { throw error }
                            try await Task.sleep(for: .milliseconds(200))
                        }
                    }
                }
            }
            try await group.waitForAll()
        }
        if TTY.isStdoutTTY {
            let noun = assets.count == 1 ? "asset" : "assets"
            Shell.print("Successfully uploaded \(assets.count) \(noun) to \(release.tagName)")
        }
    }

    static func sanitizeFileName(_ name: String) -> String {
        var value = name.folding(options: .diacriticInsensitive, locale: Locale(identifier: "en_US_POSIX"))
        if value.hasPrefix(".") { value = "default" + value }
        value = value.replacingOccurrences(of: "[^a-zA-Z0-9_+@-]+", with: ".", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: "."))
        if name != value && !value.contains(".") { value = "default." + value }
        return value
    }
}
