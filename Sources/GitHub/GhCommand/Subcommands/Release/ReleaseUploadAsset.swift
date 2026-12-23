import ArgumentParser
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
        case "txt": return "text/plain; charset=utf-8"
        case "json": return "application/json"
        case "html": return "text/html; charset=utf-8"
        case "css": return "text/css; charset=utf-8"
        case "png": return "image/png"
        case "jpg", "jpeg": return "image/jpeg"
        case "pdf": return "application/pdf"
        case "gz": return "application/gzip"
        default:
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
            let matches = try await expand(Shell.resolve(argument))
            guard !matches.isEmpty else { throw ValidationError("no matches found for `\(argument)`") }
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

    private static func expand(_ url: URL) async throws -> [URL] {
        guard url.path.contains(where: { "*?[\\".contains($0) }) else { return [url] }
        let parent = url.deletingLastPathComponent()
        if parent == url { return [url] }
        let directories = try await expand(parent)
        let pattern = try globRegex(url.lastPathComponent)
        var matches: [URL] = []
        for directory in directories {
            try await Shell.authorize(directory)
            guard let entries = try? FileManager.default.contentsOfDirectory(at: directory,
                                                                            includingPropertiesForKeys: nil) else {
                continue
            }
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
                guard let next = iterator.next() else { throw ValidationError("syntax error in pattern") }
                result += NSRegularExpression.escapedPattern(for: String(next))
            case "[":
                result += "["
                var closed = false
                while let next = iterator.next() {
                    result.append(next)
                    if next == "]" { closed = true; break }
                }
                guard closed else { throw ValidationError("syntax error in pattern") }
            default: result += NSRegularExpression.escapedPattern(for: String(char))
            }
        }
        return try NSRegularExpression(pattern: result + "$")
    }
}
