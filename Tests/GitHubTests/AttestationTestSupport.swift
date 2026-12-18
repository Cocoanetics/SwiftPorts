#if !os(Android)  // command tests depend on ArgumentParser
import Foundation
import SigstoreKit
@testable import GhCommand

/// Shared fixtures for the `gh attestation` tests: Cocoanetics/Post
/// v1.12.0's `post-1.12.0-macos.zip` attestation, recorded 2026-12-17,
/// the trusted roots TUF delivered then, and upstream gh 2.104.0's output
/// for it.
enum AttestationFixtures {
    static let postDigest = "0d96f2d479f721b3035759e5092c131b3568b67b7d442daedbb1b9f65b60e6f5"
    /// The digest of the zip with one byte changed.
    static let alteredDigest = "f6cd845e36010de7419e07684f41cf231cc29e2bb0ac99175519ad972f8d5406"

    /// Stands in for hashing the 31 MB zip, which isn't checked in.
    static func digest(_ hex: String = postDigest) -> @Sendable (String, String) async throws -> DigestedArtifact {
        { path, algorithm in DigestedArtifact(url: "file://\(GoPath.clean(path))", digest: hex, algorithm: algorithm) }
    }

    static func bundleJSON() throws -> Data {
        try FixtureLoader.data("attestation_bundle_post_v1_12_0")
    }

    /// The `trusted_root.json` `repository` delivered through TUF.
    static func trustedRootJSON(_ repository: TUFRepository) throws -> Data {
        try FixtureLoader.data(repository == .gitHub
            ? "attestation_trusted_root_github" : "attestation_trusted_root_public_good")
    }

    static func snappyBundle() throws -> Data {
        guard let url = Bundle.module.url(
            forResource: "attestation_bundle_post_v1_12_0.json", withExtension: "sn", subdirectory: "Fixtures")
        else { throw AttestationError("missing snappy fixture") }
        return try Data(contentsOf: url)
    }

    /// A fresh directory holding `name` with `contents`; returns its path.
    static func temporaryFile(_ name: String, _ contents: Data) throws -> String {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("attestation-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = directory.appendingPathComponent(name)
        try contents.write(to: file)
        return file.path
    }

    /// The bundle as a `--bundle` file.
    static func bundleFile() throws -> String {
        try temporaryFile("post-1.12.0-macos.zip.sigstore.json", bundleJSON())
    }

    /// The bundle as a `--bundle` file, with the value at `path` replaced.
    static func bundleFile(at path: [Any], _ transform: (Any) -> Any) throws -> String {
        let object = JSONEdit.update(try JSONSerialization.jsonObject(with: bundleJSON()), at: path, transform)
        return try temporaryFile("post-1.12.0-macos.zip.sigstore.json", JSONSerialization.data(withJSONObject: object))
    }

    /// The upstream `--format json` output (gh 2.104.0, UTC+1).
    static func upstreamJSON() throws -> String {
        String(decoding: try FixtureLoader.data("attestation_verify_post_format_json"), as: UTF8.self)
    }

    /// The bundle exactly as upstream re-serializes it.
    static func upstreamBundleLine() throws -> String {
        let json = try upstreamJSON()
        let start = json.range(of: "{\"attestation\":{\"bundle\":")!.upperBound
        let end = json.range(of: ",\"bundle_url\":")!.lowerBound
        return String(json[start..<end])
    }

    static let utcPlusOne = TimeZone(secondsFromGMT: 3600)!
}

/// Collects what a command writes to stdout and stderr.
final class AttestationOutput: @unchecked Sendable {
    private let lock = NSLock()
    private var stdout = ""
    private var stderr = ""

    var out: String { lock.withLock { stdout } }
    var err: String { lock.withLock { stderr } }

    func logger(tty: Bool) -> AttestationLogger {
        AttestationLogger(
            isStdoutTTY: tty, colorEnabled: false, debugEnabled: false,
            writeOut: { [self] text in lock.withLock { stdout += text } },
            writeErr: { [self] text in lock.withLock { stderr += text } })
    }
}

/// The recorded trusted roots, without touching TUF.
struct RecordedTrustedRoots: TrustedRootSource {
    func trustedRoot(_ repository: TUFRepository) async throws -> TrustedRoot {
        try TrustedRoot(json: AttestationFixtures.trustedRootJSON(repository))
    }
}

/// The URLs a fake server was asked for, in order.
final class AttestationRequestLog: @unchecked Sendable {
    private let lock = NSLock()
    private var urls: [String] = []

    func append(_ url: String) { lock.withLock { urls.append(url) } }
    var all: [String] { lock.withLock { urls } }
}

/// Edits a `JSONSerialization` object at a path of keys and indices.
enum JSONEdit {
    static func update(_ value: Any, at path: [Any], _ transform: (Any) -> Any) -> Any {
        guard let head = path.first else { return transform(value) }
        let rest = Array(path.dropFirst())
        if let key = head as? String, var object = value as? [String: Any], let child = object[key] {
            object[key] = update(child, at: rest, transform)
            return object
        }
        if let index = head as? Int, var array = value as? [Any], array.indices.contains(index) {
            array[index] = update(array[index], at: rest, transform)
            return array
        }
        return value
    }

    /// A base64 string with one bit of byte `index` flipped (negative
    /// indices count from the end).
    static func flipBit(_ value: Any, byte index: Int) -> Any {
        guard let text = value as? String, var data = Data(base64Encoded: text) else { return value }
        data[index >= 0 ? index : data.count + index] ^= 0x01
        return data.base64EncodedString()
    }
}
#endif
