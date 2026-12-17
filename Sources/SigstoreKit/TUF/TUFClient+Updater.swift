import Foundation
import ShellKit

extension TUFClient {
    /// go-tuf's `TrustedMetadata` plus the update steps that feed it.
    struct Updater {
        var root: TUFMetadata
        var timestamp: TUFMetadata?
        var snapshot: TUFMetadata?
        var targets: TUFMetadata?
        let reference: Date

        init(root: TUFMetadata, now: Date) throws {
            try root.verifyDelegate("root", root)
            self.root = root
            self.reference = now
        }

        // `unsafeLocalRefresh`
        mutating func localRefresh(directory: URL) async throws -> TUFMetadata {
            try updateTimestamp(try await Self.read(directory, "timestamp.json"))
            try updateSnapshot(try await Self.read(directory, "snapshot.json"), isTrusted: false)
            return try updateTargets(try await Self.read(directory, "targets.json"))
        }

        // `onlineRefresh`
        mutating func onlineRefresh(options: Options, directory: URL?) async throws -> TUFMetadata {
            let base = options.repositoryBaseURL
            if let directory { await TUFClient.write(root.raw, to: directory.appendingPathComponent("root.json")) }

            // Root rotation: N+1.root.json until the repository has no more.
            var next = root.version + 1
            while next < root.version + 1 + TUFClient.maxRootRotations {
                let data: Data
                do {
                    data = try await options.fetcher(URL(string: "\(base)/\(next).root.json")!, TUFClient.rootMaxLength)
                } catch let error as TUFFetchError where error.statusCode == 404 || error.statusCode == 403 {
                    break
                }
                let newRoot = try TUFMetadata(data, expectedType: "root")
                try root.verifyDelegate("root", newRoot)
                guard newRoot.version == root.version + 1 else {
                    throw SigstoreError("tuf: bad version number, expected \(root.version + 1), got \(newRoot.version)")
                }
                try newRoot.verifyDelegate("root", newRoot)
                root = newRoot
                if let directory { await TUFClient.write(data, to: directory.appendingPathComponent("root.json")) }
                next += 1
            }

            // Timestamp: a valid local copy is the rollback reference.
            if let directory, let local = try? await Self.read(directory, "timestamp.json") {
                _ = try? updateTimestamp(local)
            }
            let timestampData = try await options.fetcher(
                URL(string: "\(base)/timestamp.json")!, TUFClient.timestampMaxLength)
            // An equal version keeps the local timestamp.
            if try updateTimestamp(timestampData), let directory {
                await TUFClient.write(timestampData, to: directory.appendingPathComponent("timestamp.json"))
            }

            // Snapshot: reuse a local copy that matches the timestamp.
            var haveSnapshot = false
            if let directory, let local = try? await Self.read(directory, "snapshot.json") {
                haveSnapshot = (try? updateSnapshot(local, isTrusted: true)) != nil
            }
            if !haveSnapshot {
                guard let meta = timestamp?.meta("snapshot.json") else { throw SigstoreError("trusted timestamp not "
                    + "set") }
                let name = root.consistentSnapshot ? "\(meta.version).snapshot.json" : "snapshot.json"
                let data = try await options.fetcher(
                    URL(string: "\(base)/\(name)")!, meta.length > 0 ? Int(meta.length) : TUFClient.snapshotMaxLength)
                try updateSnapshot(data, isTrusted: false)
                if let directory { await TUFClient.write(data, to: directory.appendingPathComponent("snapshot.json")) }
            }

            // Targets: reuse a local copy that matches the snapshot.
            if let directory, let local = try? await Self.read(directory, "targets.json"),
               let targets = try? updateTargets(local) {
                return targets
            }
            guard let meta = snapshot?.meta("targets.json") else {
                throw SigstoreError("role targets not found in snapshot")
            }
            let name = root.consistentSnapshot ? "\(meta.version).targets.json" : "targets.json"
            let data = try await options.fetcher(
                URL(string: "\(base)/\(name)")!, meta.length > 0 ? Int(meta.length) : TUFClient.targetsMaxLength)
            let targets = try updateTargets(data)
            if let directory { await TUFClient.write(data, to: directory.appendingPathComponent("targets.json")) }
            return targets
        }

        /// `UpdateTimestamp`; false when the new version equals the trusted
        /// one, which then stays (go-tuf's `ErrEqualVersionNumber`).
        @discardableResult
        mutating func updateTimestamp(_ data: Data) throws -> Bool {
            if root.isExpired(at: reference) { throw SigstoreError("final root.json is expired") }
            let newTimestamp = try TUFMetadata(data, expectedType: "timestamp")
            try root.verifyDelegate("timestamp", newTimestamp)
            if let current = timestamp {
                if newTimestamp.version < current.version {
                    throw SigstoreError("tuf: new timestamp version \(newTimestamp.version) must be >= "
                        + "\(current.version)")
                }
                if newTimestamp.version == current.version { return false }
                let currentSnapshot = current.meta("snapshot.json")?.version ?? 0
                let newSnapshot = newTimestamp.meta("snapshot.json")?.version ?? 0
                if newSnapshot < currentSnapshot {
                    throw SigstoreError("tuf: new snapshot version \(newSnapshot) must be >= \(currentSnapshot)")
                }
            }
            timestamp = newTimestamp
            if newTimestamp.isExpired(at: reference) { throw SigstoreError("timestamp.json is expired") }
            return true
        }

        mutating func updateSnapshot(_ data: Data, isTrusted: Bool) throws {
            guard let timestamp else { throw SigstoreError("cannot update snapshot before timestamp") }
            if timestamp.isExpired(at: reference) { throw SigstoreError("timestamp.json is expired") }
            guard let meta = timestamp.meta("snapshot.json") else { throw SigstoreError("snapshot.json not in "
                + "timestamp meta") }
            if !isTrusted { try meta.verify(data) }
            let newSnapshot = try TUFMetadata(data, expectedType: "snapshot")
            try root.verifyDelegate("snapshot", newSnapshot)
            if let current = snapshot {
                for name in current.metaNames {
                    guard let newInfo = newSnapshot.meta(name) else {
                        throw SigstoreError("tuf: new snapshot is missing info for \(name)")
                    }
                    if newInfo.version < (current.meta(name)?.version ?? 0) {
                        throw SigstoreError("tuf: expected \(name) version \(current.meta(name)?.version ?? 0), got "
                            + "\(newInfo.version)")
                    }
                }
            }
            snapshot = newSnapshot
            if newSnapshot.isExpired(at: reference) { throw SigstoreError("snapshot.json is expired") }
            if newSnapshot.version != meta.version {
                throw SigstoreError("tuf: expected \(meta.version), got \(newSnapshot.version)")
            }
        }

        mutating func updateTargets(_ data: Data) throws -> TUFMetadata {
            guard let snapshot, let timestamp else { throw SigstoreError("cannot load targets before snapshot") }
            if snapshot.isExpired(at: reference) { throw SigstoreError("snapshot.json is expired") }
            if snapshot.version != timestamp.meta("snapshot.json")?.version {
                throw SigstoreError("tuf: snapshot version does not match timestamp")
            }
            guard let meta = snapshot.meta("targets.json") else {
                throw SigstoreError("snapshot does not contain information for targets")
            }
            try meta.verify(data)
            let newTargets = try TUFMetadata(data, expectedType: "targets")
            try root.verifyDelegate("targets", newTargets)
            if newTargets.version != meta.version {
                throw SigstoreError("tuf: expected targets version \(meta.version), got \(newTargets.version)")
            }
            if newTargets.isExpired(at: reference) { throw SigstoreError("new targets is expired") }
            targets = newTargets
            return newTargets
        }

        static func read(_ directory: URL, _ name: String) async throws -> Data {
            let url = directory.appendingPathComponent(name)
            try await Shell.authorize(url)
            return try Data(contentsOf: url)
        }
    }
}
