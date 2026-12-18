import Foundation
import ShellKit

/// Docker/Podman keychain selection from go-containerregistry v0.22.1.
/// Credentials belong to registries, independently of gh's API credentials.
struct OCIRegistryKeychain: Sendable {
    var environment: @Sendable (String) -> String? = { Shell.env($0) }
    var home: URL = FileManager.default.homeDirectoryForCurrentUser
    var helper: @Sendable (String, String) async throws -> OCIRegistryCredential = OCIRegistryKeychain.runHelper

    func resolve(_ reference: OCIReference) async throws -> OCIRegistryCredential {
        guard let file = configFile() else { return OCIRegistryCredential() }
        try await Shell.authorize(file)
        let data = try Data(contentsOf: file)
        let config = data.isEmpty ? Configuration() : try JSONDecoder().decode(Configuration.self, from: data)
        for target in [reference.context, reference.registry] {
            let key = target == "index.docker.io" ? "https://index.docker.io/v1/" : target
            let store = config.credHelpers?[key] ?? config.credsStore ?? ""
            let credential: OCIRegistryCredential
            if !store.isEmpty {
                credential = try await helper(store, key)
            } else {
                credential = config.auths?[key] ?? config.auths?.first {
                    Self.hostname($0.key) == key
                }?.value ?? OCIRegistryCredential()
            }
            if credential != OCIRegistryCredential() { return credential }
        }
        return OCIRegistryCredential()
    }

    private struct Configuration: Decodable {
        var auths: [String: OCIRegistryCredential]?
        var credsStore: String?
        var credHelpers: [String: String]?
    }

    private static func hostname(_ key: String) -> String {
        let value = key.replacingOccurrences(of: "https://", with: "").replacingOccurrences(of: "http://", with: "")
        return String(value.split(separator: "/", maxSplits: 1).first ?? "")
    }

    private func configFile() -> URL? {
        func exists(_ file: URL) -> Bool {
            var directory: ObjCBool = false
            return FileManager.default.fileExists(atPath: file.path, isDirectory: &directory) && !directory.boolValue
        }
        let docker = environment("DOCKER_CONFIG").flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0) }
            ?? home.appendingPathComponent(".docker")
        if exists(home.appendingPathComponent(".docker/config.json"))
            || exists(docker.appendingPathComponent("config.json")) {
            let file = docker.appendingPathComponent("config.json")
            return exists(file) ? file : nil
        }
        if let path = environment("REGISTRY_AUTH_FILE"), !path.isEmpty, exists(URL(fileURLWithPath: path)) {
            return URL(fileURLWithPath: path)
        }
        if let runtime = environment("XDG_RUNTIME_DIR"), !runtime.isEmpty {
            let file = URL(fileURLWithPath: runtime).appendingPathComponent("containers/auth.json")
            if exists(file) { return file }
        }
        let config = environment("XDG_CONFIG_HOME").flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0) }
            ?? home.appendingPathComponent(".config")
        let file = config.appendingPathComponent("containers/auth.json")
        return exists(file) ? file : nil
    }

    /// Docker helpers are external programs. Only desktop macOS/Linux hosts
    /// may launch them; sandboxed embedders can use inline registry auth.
    private static func runHelper(_ name: String, server: String) async throws -> OCIRegistryCredential {
        #if os(macOS) || os(Linux)
        let executable = "docker-credential-" + name
        guard !name.contains("/"), !name.contains("\\"),
              let path = (Shell.env("PATH") ?? "").split(separator: ":").map({
                  URL(fileURLWithPath: String($0)).appendingPathComponent(executable)
              }).first(where: { FileManager.default.isExecutableFile(atPath: $0.path) }) else {
            throw AttestationError("error getting credentials - executable \(executable) not found in PATH")
        }
        try await Shell.authorize(path)
        return try await Task.detached {
            let process = Process()
            process.executableURL = path
            process.arguments = ["get"]
            let input = Pipe(), output = Pipe()
            process.standardInput = input
            process.standardOutput = output
            process.standardError = output
            try process.run()
            try input.fileHandleForWriting.write(contentsOf: Data((server + "\n").utf8))
            try input.fileHandleForWriting.close()
            let data = try output.fileHandleForReading.readToEnd() ?? Data()
            process.waitUntilExit()
            if process.terminationStatus != 0 {
                if String(decoding: data, as: UTF8.self).contains("credentials not found in native keychain") {
                    return OCIRegistryCredential()
                }
                throw AttestationError("error getting credentials - err: exit status \(process.terminationStatus)")
            }
            let fields = try JSONSerialization.jsonObject(with: data) as? [String: String] ?? [:]
            let username = fields["Username"] ?? "", secret = fields["Secret"] ?? ""
            return username == "<token>" ? OCIRegistryCredential(identityToken: secret)
                : OCIRegistryCredential(username: username, password: secret)
        }.value
        #else
        throw AttestationError("docker credential helpers are not supported on this platform")
        #endif
    }
}
