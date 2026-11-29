import ArgumentParser
import Foundation

/// Where command output goes. `standard` writes straight to the process's stdout/stderr
/// (unbuffered, so a "about to play…" notice is visible before audio starts); `capturing()`
/// keeps everything in memory for tests.
final class Console {
    private let writeOut: (String) -> Void
    private let writeErr: (String) -> Void
    private(set) var capturedOut = ""
    private(set) var capturedErr = ""
    private let captures: Bool

    init(out: @escaping (String) -> Void, err: @escaping (String) -> Void) {
        writeOut = out; writeErr = err; captures = false
    }

    private init(capturing: Void) {
        writeOut = { _ in }; writeErr = { _ in }; captures = true
    }

    /// Real stdout/stderr.
    static let standard = Console(
        out: { FileHandle.standardOutput.write(Data($0.utf8)) },
        err: { FileHandle.standardError.write(Data($0.utf8)) })

    /// In-memory console for tests.
    static func capturing() -> Console { Console(capturing: ()) }

    /// Writes a line to stdout.
    func out(_ line: String) {
        let s = line.hasSuffix("\n") ? line : line + "\n"
        if captures { capturedOut += s } else { writeOut(s) }
    }

    /// Writes a line to stderr.
    func err(_ line: String) {
        let s = line.hasSuffix("\n") ? line : line + "\n"
        if captures { capturedErr += s } else { writeErr(s) }
    }
}

/// Exit codes used by `mpcal` (in addition to ArgumentParser's 64 for usage/validation errors).
enum MPCalExit {
    /// Operation failed (I/O, parse error, missing item…).
    static let failure: Int32 = 1
    /// Refused for audio-safety reasons (physical output without `--allow-physical-output`…).
    static let safetyRefusal: Int32 = 3
    /// `verify` ran but the measurement is outside tolerance.
    static let verificationFailed: Int32 = 4
    /// Usage / validation error (same as ArgumentParser's `ExitCode.validationFailure`).
    static let usage: Int32 = 64
}

/// A user-facing error with a stable machine-readable `code` and an exit status.
struct CLIError: Error, CustomStringConvertible, Equatable {
    var code: String
    var message: String
    var exitCode: Int32

    var description: String { message }

    static func failure(_ message: String, code: String = "failure") -> CLIError {
        CLIError(code: code, message: message, exitCode: MPCalExit.failure)
    }
    static func notFound(_ message: String) -> CLIError {
        CLIError(code: "not-found", message: message, exitCode: MPCalExit.failure)
    }
    static func usage(_ message: String) -> CLIError {
        CLIError(code: "usage", message: message, exitCode: MPCalExit.usage)
    }
    static func safety(_ message: String) -> CLIError {
        CLIError(code: "safety-refusal", message: message, exitCode: MPCalExit.safetyRefusal)
    }
}

/// Per-invocation output helper: JSON document on stdout in `--json` mode, text otherwise.
struct CommandIO {
    let console: Console
    let json: Bool

    /// Emits the command's result: `value` as JSON, or `human()` as text.
    func emit<T: Encodable>(_ value: T, human: () -> String) throws {
        if json {
            console.out(try CalJSON.string(value))
        } else {
            let text = human()
            if !text.isEmpty { console.out(text) }
        }
    }

    /// Progress / informational text. Goes to stderr in JSON mode so stdout stays one document.
    func note(_ line: String) {
        if json { console.err(line) } else { console.out(line) }
    }

    /// A warning, always on stderr.
    func warn(_ line: String) { console.err("warning: \(line)") }
}

/// JSON configuration shared by measurement files and `--json` output: pretty-printed, sorted
/// keys, ISO-8601 dates, non-finite numbers as the strings "Infinity" / "-Infinity" / "NaN".
enum CalJSON {
    static func encoder() -> JSONEncoder {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        e.dateEncodingStrategy = .iso8601
        e.nonConformingFloatEncodingStrategy = .convertToString(positiveInfinity: "Infinity",
                                                                negativeInfinity: "-Infinity", nan: "NaN")
        return e
    }

    static func decoder() -> JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        d.nonConformingFloatDecodingStrategy = .convertFromString(positiveInfinity: "Infinity",
                                                                  negativeInfinity: "-Infinity", nan: "NaN")
        return d
    }

    static func string<T: Encodable>(_ value: T) throws -> String {
        String(decoding: try encoder().encode(value), as: UTF8.self)
    }
}

/// Small text-formatting helpers for human output.
enum Fmt {
    static func db(_ v: Double?, _ decimals: Int = 1) -> String {
        guard let v else { return "-" }
        guard v.isFinite else { return v > 0 ? "+inf" : (v < 0 ? "-inf" : "nan") }
        return String(format: "%+.\(decimals)f", v)
    }

    static func num(_ v: Double, _ decimals: Int = 2) -> String {
        guard v.isFinite else { return "\(v)" }
        return String(format: "%.\(decimals)f", v)
    }

    static func hz(_ v: Double) -> String {
        if v >= 1000 {
            let k = v / 1000
            return (k == k.rounded() ? String(format: "%.0f", k) : String(format: "%.3g", k)) + "k"
        }
        return v == v.rounded() ? String(format: "%.0f", v) : String(format: "%.1f", v)
    }

    /// Left-aligned table with a header row.
    static func table(_ header: [String], _ rows: [[String]]) -> String {
        let all = [header] + rows
        let widths = header.indices.map { i in all.map { i < $0.count ? $0[i].count : 0 }.max() ?? 0 }
        func line(_ r: [String]) -> String {
            r.enumerated().map { i, c in i == r.count - 1 ? c : c.padding(toLength: widths[i], withPad: " ", startingAt: 0) }
                .joined(separator: "  ")
        }
        return ([line(header)] + rows.map(line)).joined(separator: "\n")
    }
}
