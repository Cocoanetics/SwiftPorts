import Foundation

/// Runtime upload failures use exit 1, without ArgumentParser's usage block.
enum ReleaseUploadError: Error, LocalizedError, Equatable {
    case duplicateAssets([String])
    case invalidUploadURL
    case noMatches(String)
    case invalidPattern

    var errorDescription: String? {
        switch self {
        case .duplicateAssets(let names):
            return "asset under the same name already exists: [\(names.joined(separator: " "))]"
        case .invalidUploadURL: return "Invalid release upload URL"
        case .noMatches(let pattern): return "no matches found for `\(pattern)`"
        case .invalidPattern: return "syntax error in pattern"
        }
    }
}
