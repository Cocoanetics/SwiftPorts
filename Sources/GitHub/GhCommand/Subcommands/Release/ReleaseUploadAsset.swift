import Foundation
import ShellKit
#if canImport(UniformTypeIdentifiers)
import UniformTypeIdentifiers
#endif

struct ReleaseUploadAsset: Sendable {
    let url: URL
    let label: String

    var contentType: String {
        let name = url.lastPathComponent.lowercased()
        let ext = name.hasSuffix(".tar.gz") ? "tar.gz" : url.pathExtension.lowercased()
        switch ext {
        case "zip": return "application/zip"
        case "js": return "application/javascript"
        case "tar": return "application/x-tar"
        case "tgz", "tar.gz": return "application/x-gtar"
        case "bz2": return "application/x-bzip2"
        case "dmg": return "application/x-apple-diskimage"
        case "rpm": return "application/x-rpm"
        case "deb": return "application/x-debian-package"
        default:
            if let type = Self.builtinMIMETypes[ext] { return type }
            #if canImport(UniformTypeIdentifiers)
            if let type = UTType(filenameExtension: ext)?.preferredMIMEType { return type }
            #endif
            return "application/octet-stream"
        }
    }

    static func fromArguments(_ arguments: [String]) async throws -> [Self] {
        var paths: [(URL, String)] = []
        // Upstream expands unlabeled paths first; labeled paths are literal.
        for argument in arguments where !argument.contains("#") {
            let matches = try await expand(argument)
            guard !matches.isEmpty else { throw ReleaseUploadError.noMatches(argument) }
            paths += matches.map { ($0, "") }
        }
        for argument in arguments where argument.contains("#") {
            if let separator = argument.firstIndex(of: "#"), separator != argument.startIndex {
                paths.append((Shell.resolve(String(argument[..<separator])),
                              String(argument[argument.index(after: separator)...])))
            } else {
                paths.append((Shell.resolve(argument), ""))
            }
        }
        var assets: [Self] = []
        for (url, label) in paths {
            try await Shell.authorize(url)
            _ = try FileManager.default.attributesOfItem(atPath: url.path)
            assets.append(Self(url: url, label: label))
        }
        return assets
    }

    private static func expand(_ argument: String) async throws -> [URL] {
        // Resolve only the literal prefix. A cwd or mapped host path can itself
        // contain glob metacharacters, which are never part of the pattern.
        guard argument.contains(where: { "*?[\\".contains($0) }) else {
            // Windows directory enumeration needs the canonical directory URL,
            // rather than a URL ending in `/.` from a basename-only glob.
            let url = (argument.isEmpty ? Shell.currentDirectory : Shell.resolve(argument)).standardizedFileURL
            try await Shell.authorize(url)
            guard (try? FileManager.default.attributesOfItem(atPath: url.path)) != nil else { return [] }
            return [url]
        }
        let path = argument as NSString
        let pattern = try globRegex(path.lastPathComponent)
        let directories = try await expand(path.deletingLastPathComponent)
        var matches: [URL] = []
        for directory in directories {
            try await Shell.authorize(directory)
            guard let entries = try? FileManager.default.contentsOfDirectory(
                at: directory, includingPropertiesForKeys: nil) else { continue }
            matches += entries.filter { pattern.firstMatch(in: $0.lastPathComponent,
                range: NSRange($0.lastPathComponent.startIndex..., in: $0.lastPathComponent)) != nil }
        }
        return matches.sorted { $0.path < $1.path }
    }

    private static func globRegex(_ glob: String) throws -> NSRegularExpression {
        var result = "^"
        var iterator = glob.makeIterator()
        while let char = iterator.next() {
            switch char {
            case "*": result += ".*"
            case "?": result += "."
            case "\\":
                guard let next = iterator.next() else { throw ReleaseUploadError.invalidPattern }
                result += NSRegularExpression.escapedPattern(for: String(next))
            case "[":
                result += "["
                var closed = false
                while let next = iterator.next() {
                    result.append(next)
                    if next == "]" { closed = true; break }
                }
                guard closed else { throw ReleaseUploadError.invalidPattern }
            default: result += NSRegularExpression.escapedPattern(for: String(char))
            }
        }
        do { return try NSRegularExpression(pattern: result + "$") }
        catch { throw ReleaseUploadError.invalidPattern }
    }
}
