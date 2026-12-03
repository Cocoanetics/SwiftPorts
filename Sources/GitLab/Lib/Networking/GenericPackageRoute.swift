import Foundation

enum GenericPackageRoute {
    static func url(
        host: String, project: String, packageName: String, packageVersion: String, fileName: String
    ) throws -> URL {
        // Do not access Configuration.apiRoot: malformed configuration must throw, not trap.
        guard !host.contains("://"), !host.contains("\\"), !host.contains(where: { $0.isWhitespace || $0.isNewline }),
              var base = URLComponents(string: "https://" + host),
              base.scheme == "https", let hostname = base.host, !hostname.isEmpty,
              base.user == nil, base.password == nil, base.query == nil, base.fragment == nil,
              base.port.map({ (1...65535).contains($0) }) ?? true,
              !hostname.contains("%"), base.url != nil else {
            throw GenericPackageFailure.invalidRoute.apiError
        }
        let prefix = base.percentEncodedPath.split(separator: "/", omittingEmptySubsequences: true)
        guard prefix.allSatisfy({ segment in
            let decoded = String(segment).removingPercentEncoding ?? ""
            return !decoded.isEmpty && decoded != "." && decoded != ".."
                && !decoded.contains("\\") && !decoded.contains("/")
        }) else { throw GenericPackageFailure.invalidRoute.apiError }
        let values = [project, packageName, packageVersion]
        let files = fileName.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard (values + files).allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else {
            throw GenericPackageFailure.invalidRoute.apiError
        }
        let root = base.percentEncodedPath.hasSuffix("/")
            ? String(base.percentEncodedPath.dropLast()) : base.percentEncodedPath
        base.percentEncodedPath = root + "/api/v4/projects/" + escape(project)
            + "/packages/generic/" + escape(packageName) + "/" + escape(packageVersion)
            + "/" + files.map(escape).joined(separator: "/")
        guard let url = base.url else { throw GenericPackageFailure.invalidRoute.apiError }
        return url
    }

    /// Escape UTF-8 bytes, including literal percent signs and dots (upstream PathEscape).
    static func escape(_ value: String) -> String {
        value.utf8.map { byte in
            switch byte {
            case 65...90, 97...122, 48...57, 45, 95, 126: return String(UnicodeScalar(byte))
            default: return String(format: "%%%02X", byte)
            }
        }.joined()
    }

    static func sameOrigin(_ lhs: URL, _ rhs: URL) -> Bool {
        let leftScheme = lhs.scheme?.lowercased()
        let rightScheme = rhs.scheme?.lowercased()
        return leftScheme == rightScheme
            && lhs.host?.lowercased() == rhs.host?.lowercased()
            && (lhs.port ?? (leftScheme == "https" ? 443 : 80))
                == (rhs.port ?? (rightScheme == "https" ? 443 : 80))
    }

    static func redirect(_ location: String?, from source: URL, secrets: [String]) throws -> URL {
        guard let location, !location.isEmpty,
              !location.contains("\\"),
              !location.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 127 }),
              let destination = URL(string: location, relativeTo: source)?.absoluteURL,
              let components = URLComponents(url: destination, resolvingAgainstBaseURL: true),
              let scheme = components.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let host = components.host, !host.isEmpty,
              components.user == nil, components.password == nil,
              components.port.map({ (1...65535).contains($0) }) ?? true,
              !(source.scheme?.lowercased() == "https" && scheme != "https") else {
            throw GenericPackageFailure.redirectRejected.apiError
        }
        var decoded = destination.absoluteString
        // Inspect both encoded and decoded representations; never expose either in an error.
        for _ in 0..<4 {
            guard !secrets.contains(where: { !$0.isEmpty && decoded.contains($0) }) else {
                throw GenericPackageFailure.redirectRejected.apiError
            }
            guard let next = decoded.removingPercentEncoding, next != decoded else { break }
            decoded = next
        }
        return destination
    }
}
