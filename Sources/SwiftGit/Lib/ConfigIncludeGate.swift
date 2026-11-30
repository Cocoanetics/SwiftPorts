import Foundation
import CGitKit
import ShellKit
import ForgeKit

/// Lets libgit2 read an `[include]` file only once the sandbox has
/// authorised it. The sandbox gate is async and libgit2 asks synchronously,
/// so a file not yet authorised is refused and remembered: the caller
/// authorises it, then reads the config again.
final class ConfigIncludeGate: @unchecked Sendable {
    let enforcing: Bool
    private let lock = NSLock()
    private var allowed: Set<String> = []
    private var refused: String?
    private var denial: (any Error)?

    /// - Parameter enforcing: whether there is a sandbox to ask; without
    ///   one every include is read, as git does.
    init(enforcing: Bool) {
        self.enforcing = enforcing
    }

    func isAllowed(_ path: String) -> Bool {
        guard enforcing else { return true }
        return lock.withLock { allowed.contains(path) }
    }

    /// Whether `path` may be read; one that may not is kept as the next
    /// one to authorise.
    fileprivate func permits(_ path: String) -> Bool {
        guard enforcing else { return true }
        return lock.withLock {
            if allowed.contains(path) { return true }
            refused = path
            return false
        }
    }

    func refuse(_ path: String) {
        lock.withLock { refused = path }
    }

    private func takeRefused() -> String? {
        lock.withLock {
            defer { refused = nil }
            return refused
        }
    }

    func allow(_ path: String) {
        lock.withLock { _ = allowed.insert(path) }
    }

    func recordDenial(_ error: any Error) {
        lock.withLock {
            if denial == nil { denial = error }
        }
    }

    func takeDenial() -> (any Error)? {
        lock.withLock {
            defer { denial = nil }
            return denial
        }
    }

    static func readablePath(_ path: String) -> String {
        // Authorise the path libgit2 will open. On Windows it may report
        // `C:\repo\extra.cfg` while the sandbox prefix check uses `C:/repo/...`,
        // so only that platform rewrites separators. On Unix `\` is part of
        // the name: authorising the slash form would approve a different file.
        #if os(Windows)
        return path.replacingOccurrences(of: "\\", with: "/")
        #else
        return path
        #endif
    }

    /// Authorises the file the last read was refused, so the next read can
    /// open it. `false` when nothing was refused (the failure was not the
    /// gate's). Throws the sandbox's denial.
    func authorizeRefused() async throws -> Bool {
        guard let path = takeRefused() else { return false }
        try await Shell.authorize(URL(fileURLWithPath: Self.readablePath(path)))
        allow(path)
        return true
    }

    /// Runs `body` with this gate deciding the include files its config
    /// reads on the calling thread.
    func run<T>(_ body: () throws -> T) rethrows -> T {
        var previousCallback: gitkit_config_include_cb?
        var previousPayload: UnsafeMutableRawPointer?
        let payload = Unmanaged.passUnretained(self).toOpaque()
        gitkit_config_set_thread_include_callback(
            { path, _, _, payload in
                guard let path, let payload else { return 1 }
                let gate = Unmanaged<ConfigIncludeGate>.fromOpaque(payload).takeUnretainedValue()
                return gate.permits(String(cString: path)) ? 0 : 1
            }, payload, &previousCallback, &previousPayload)
        defer {
            gitkit_config_set_thread_include_callback(previousCallback, previousPayload, nil, nil)
        }
        return try withExtendedLifetime(self) { try body() }
    }

    private final class OnDemandAuthorizer {
        let decide: (String) -> Bool
        init(_ decide: @escaping (String) -> Bool) { self.decide = decide }
    }

    /// Runs `body` with a custom include decider on the calling thread, so an
    /// outer synchronous operation can authorize late includes without replaying
    /// host mutations.
    func run<T>(authorizing decide: @escaping (String) -> Bool, _ body: () throws -> T) rethrows -> T {
        let box = OnDemandAuthorizer(decide)
        var previousCallback: gitkit_config_include_cb?
        var previousPayload: UnsafeMutableRawPointer?
        let payload = Unmanaged.passUnretained(box).toOpaque()
        gitkit_config_set_thread_include_callback(
            { path, _, _, payload in
                guard let path, let payload else { return 1 }
                let box = Unmanaged<OnDemandAuthorizer>.fromOpaque(payload).takeUnretainedValue()
                return box.decide(String(cString: path)) ? 0 : 1
            }, payload, &previousCallback, &previousPayload)
        defer {
            gitkit_config_set_thread_include_callback(previousCallback, previousPayload, nil, nil)
        }
        return try withExtendedLifetime(box) { try body() }
    }
}

extension GitClient {

    /// `Libgit2Sandboxing.runIsolated` with the sandbox deciding which
    /// `[include]` files libgit2 may read meanwhile: global, system and
    /// repository configs alike. A file not yet authorised fails the run,
    /// which is repeated once the sandbox has allowed it (or the denial is
    /// thrown). Without a sandbox nothing is gated. The shell's
    /// `GIT_CONFIG_*` plan is applied for the run, as ``isolated`` did.
    func isolatedGated<T>(
        deferFilterFailures: Bool = false, retryIncludes: Bool = true,
        cancellation: BlockingBridgeCancellation? = nil, _ body: () throws -> T
    ) async throws -> T {
        if let filterContext {
            guard borrowsIsolation else { throw GitFilterOperationContext.Failure.unsupportedOperation }
            return try await filterContext.isolated(body)
        }
        let cancellation = cancellation ?? BlockingBridgeCancellation()
        return try await withTaskCancellationHandler {
            try cancellation.checkCancellation()
            return try await isolatedGated(
                deferFilterFailures: deferFilterFailures, retryIncludes: retryIncludes,
                cancellation: cancellation, body: body)
        } onCancel: {
            cancellation.cancel()
        }
    }

    private func isolatedGated<T>(
        deferFilterFailures: Bool, retryIncludes: Bool,
        cancellation: BlockingBridgeCancellation, body: () throws -> T
    ) async throws -> T {
        let plan = try await environmentConfig()
        let gate = ConfigIncludeGate(enforcing: Shell.current.sandbox != nil)
        while true {
            // Each attempt reads the config afresh: only the last one's
            // diagnostics are printed, before what it returns or throws.
            let diagnostics = ConfigDiagnosticSink()
            do {
                // Waiting for the run suspends rather than blocks (see
                // `Libgit2Turnstile`).
                let snapshot = Libgit2Sandboxing.shared.snapshot(for: Shell.current.sandbox, environment: plan)
                let value = try await Libgit2Turnstile.shared.run(sharing: snapshot) {
                    try cancellation.checkCancellation()
                    return try BlockingBridgeCancellationScope.withValue(cancellation) {
                        try Libgit2Sandboxing.shared.runIsolated(
                            Shell.current.sandbox, environment: plan, diagnostics: diagnostics) {
                            let context = GitFilterOperationContext(
                                shell: Shell.current, credentials: credentials, environment: plan, gate: gate,
                                deferFilterFailures: deferFilterFailures, cancellation: cancellation)
                            return try context.run {
                                if retryIncludes {
                                    return try gate.run(body)
                                }
                                return try context.rethrowDenial {
                                    try gate.run(authorizing: { context.authorizeInclude($0) }, body)
                                }
                            }
                        }
                    }
                }
                try cancellation.checkCancellation()
                diagnostics.print()
                return value
            } catch {
                let retry: Bool
                do {
                    // The native body and its configuration restoration have
                    // unwound. Cancellation must not replay a host mutation,
                    // even if libgit2 returned an include/transport error.
                    try cancellation.checkCancellation()
                    retry = retryIncludes ? try await gate.authorizeRefused() : false
                } catch let denial {
                    diagnostics.print()
                    throw denial
                }
                guard retry else {
                    diagnostics.print()
                    throw error
                }
            }
        }
    }
}

/// Runs `body` on this thread with the sandbox deciding which `[include]`
/// files libgit2 may open. Without a sandbox every include is read. A
/// denied include throws the sandbox denial. The body can run again after
/// each file is authorised, so it has to be safe to repeat.
public func withAuthorizedConfigIncludes<T>(_ body: () throws -> T) async throws -> T {
    let gate = ConfigIncludeGate(enforcing: Shell.current.sandbox != nil)
    while true {
        do {
            // `~/filters.cfg` expands through libgit2's process-global homedir.
            // Use the calling shell's home and the same isolation lock as
            // `isolatedGated`, so a previous shell cannot choose this include.
            let snapshot = Libgit2Sandboxing.shared.snapshot(for: Shell.current.sandbox)
            return try await Libgit2Turnstile.shared.run(sharing: snapshot) {
                try Libgit2Sandboxing.shared.runIsolated(Shell.current.sandbox) {
                    try gate.run(body)
                }
            }
        } catch {
            guard try await gate.authorizeRefused() else { throw error }
        }
    }
}
