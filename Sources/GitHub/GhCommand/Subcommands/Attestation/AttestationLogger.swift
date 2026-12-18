import ForgeKit
import Foundation
import ShellKit

/// gh's attestation `io.Handler`: progress goes to stderr, and only when
/// stdout is a terminal, so piped and `--format json` runs stay quiet;
/// verbose lines additionally need `GH_DEBUG`. Colors follow gh's color
/// scheme (`\e[0;31m` red, `\e[0;32m` green) when color is enabled.
struct AttestationLogger: Sendable {
    let isStdoutTTY: Bool
    let colorEnabled: Bool
    let debugEnabled: Bool
    private let writeOut: @Sendable (String) -> Void
    private let writeErr: @Sendable (String) -> Void

    init(
        isStdoutTTY: Bool,
        colorEnabled: Bool,
        debugEnabled: Bool,
        writeOut: @escaping @Sendable (String) -> Void,
        writeErr: @escaping @Sendable (String) -> Void
    ) {
        self.isStdoutTTY = isStdoutTTY
        self.colorEnabled = colorEnabled
        self.debugEnabled = debugEnabled
        self.writeOut = writeOut
        self.writeErr = writeErr
    }

    static func live() -> AttestationLogger {
        AttestationLogger(
            isStdoutTTY: TTY.isStdoutTTY,
            colorEnabled: TTY.isStdoutColorEnabled,
            debugEnabled: isDebugEnabled(),
            writeOut: { Shell.current.stdout.write(Data($0.utf8)) },
            writeErr: { Shell.current.stderr.write(Data($0.utf8)) })
    }

    /// `utils.IsDebugEnabled`: `GH_DEBUG`, else the legacy `DEBUG`.
    static func isDebugEnabled() -> Bool {
        if let value = Shell.env("GH_DEBUG") {
            return !["false", "0", "no", ""].contains(value)
        }
        return ["true", "1", "yes", "api"].contains(Shell.env("DEBUG") ?? "")
    }

    /// `Printf`: stderr, TTY only, no newline added.
    func printf(_ text: String) {
        guard isStdoutTTY else { return }
        writeErr(text)
    }

    /// `Println`: stderr, TTY only.
    func println(_ text: String) {
        printf(text + "\n")
    }

    /// `VerbosePrintf`: stderr, TTY and debug only.
    func verbosePrintf(_ text: String) {
        guard debugEnabled else { return }
        printf(text)
    }

    /// `VerbosePrint`: like `VerbosePrintf` with a newline.
    func verbosePrint(_ text: String) {
        verbosePrintf(text + "\n")
    }

    /// Plain stdout, whatever the terminal.
    func out(_ text: String) {
        writeOut(text)
    }

    /// Unconditional stderr, for the final error.
    func error(_ text: String) {
        writeErr(text)
    }

    /// `PrintBulletPoints`: `label:<dots> value` rows aligned on the
    /// longest label, then a blank line.
    func printBulletPoints(_ rows: [(String, String)]) {
        printf(Self.alignedRows(rows) + "\n")
    }

    static func alignedRows(_ rows: [(String, String)]) -> String {
        let width = rows.map(\.0.utf8.count).max() ?? 0
        return rows.map { "\($0.0):\(String(repeating: ".", count: width - $0.0.utf8.count)) \($0.1)\n" }.joined()
    }

    func red(_ text: String) -> String {
        colorEnabled ? "\u{1B}[0;31m\(text)\u{1B}[0m" : text
    }

    func green(_ text: String) -> String {
        colorEnabled ? "\u{1B}[0;32m\(text)\u{1B}[0m" : text
    }
}
