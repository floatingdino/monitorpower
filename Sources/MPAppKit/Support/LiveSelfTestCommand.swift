import Foundation
import MPEngine

/// `--live-selftest <output.json>` (or env `MP_LIVE_SELFTEST_OUT=<output.json>`): runs ``LiveSelfTest`` under the
/// app's own TCC identity, writes the pretty-printed JSON result, prints a one-line summary and exits 0 on pass,
/// 1 otherwise (2 when the result could not be written, 64 on a usage error).
///
/// Nothing of the normal app starts: no correction engine, no ProfileStore, no login item, no menu-bar UI. Only
/// virtual simulator devices are used (see ``LiveSelfTest``). Launch the bundle so TCC attributes the permission
/// requests to it:
///
///     open -W -n dist/MonitorPower.app --args --live-selftest /abs/path/selftest.json
///
/// Optional env: `MP_LIVE_SELFTEST_WAIT` = seconds to wait for the permission prompts (default 60).
public enum LiveSelfTestCommand {
    public struct Request: Equatable, Sendable {
        public var outputPath: String
        public var permissionWaitSeconds: Double
        public init(outputPath: String, permissionWaitSeconds: Double) {
            self.outputPath = outputPath
            self.permissionWaitSeconds = permissionWaitSeconds
        }
    }

    public enum ParseError: Error, Equatable { case missingPath }

    /// nil when the mode was not requested. The argument wins over the environment variable. Relative paths resolve
    /// against the current directory (which is `/` under `open`, so pass an absolute path).
    public static func request(arguments: [String], environment: [String: String]) -> Result<Request, ParseError>? {
        let wait = Double(environment["MP_LIVE_SELFTEST_WAIT"] ?? "").flatMap { $0 >= 0 ? $0 : nil } ?? 60
        var path: String?
        if let i = arguments.firstIndex(of: "--live-selftest") {
            guard arguments.indices.contains(i + 1), !arguments[i + 1].hasPrefix("-") else { return .failure(.missingPath) }
            path = arguments[i + 1]
        } else if let p = arguments.first(where: { $0.hasPrefix("--live-selftest=") }) {
            path = String(p.dropFirst("--live-selftest=".count))
            if path?.isEmpty == true { return .failure(.missingPath) }
        } else if let e = environment["MP_LIVE_SELFTEST_OUT"], !e.isEmpty {
            path = e
        } else {
            return nil
        }
        let expanded = ((path ?? "") as NSString).expandingTildeInPath
        let absolute = expanded.hasPrefix("/") ? expanded
            : URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent(expanded).path
        return .success(Request(outputPath: absolute, permissionWaitSeconds: wait))
    }

    /// Exit code for a result.
    public static func exitCode(for result: LiveSelfTest.Result) -> Int32 { result.outcome == .pass ? 0 : 1 }

    /// Pretty-printed, key-sorted JSON with ISO-8601 dates.
    public static func encode(_ result: LiveSelfTest.Result) throws -> Data {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        enc.dateEncodingStrategy = .iso8601
        return try enc.encode(result)
    }

    /// Writes the result and returns the process exit code.
    public static func write(_ result: LiveSelfTest.Result, to path: String) -> Int32 {
        do {
            let url = URL(fileURLWithPath: path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try encode(result).write(to: url, options: .atomic)
        } catch {
            FileHandle.standardError.write(Data("live self-test: could not write \(path): \(error)\n".utf8))
            print(result.summary)
            return 2
        }
        print(result.summary)
        return exitCode(for: result)
    }

    /// Entry point from `main`: returns nil when the mode was not requested; otherwise runs the self-test and
    /// never returns (exits the process).
    ///
    /// The measurement runs on a background thread while the main thread only services its run loop / main queue.
    /// No `NSApplication` is created (so AppKit never tries to open the path argument as a document, and the app's
    /// delegate / scenes never exist); TCC prompts are shown by the system on behalf of the bundle, which needs no UI
    /// of its own. LSUIElement keeps it out of the Dock either way.
    public static func runIfRequested(arguments: [String] = CommandLine.arguments,
                                      environment: [String: String] = ProcessInfo.processInfo.environment) -> Never? {
        guard let parsed = request(arguments: arguments, environment: environment) else { return nil }
        let req: Request
        switch parsed {
        case .success(let r): req = r
        case .failure:
            FileHandle.standardError.write(Data("usage: --live-selftest <output.json>  (or MP_LIVE_SELFTEST_OUT=<output.json>)\n".utf8))
            exit(64)
        }
        let options = LiveSelfTest.Options(permissionWaitSeconds: req.permissionWaitSeconds) { line in
            FileHandle.standardError.write(Data("live self-test: \(line)\n".utf8))
        }
        Thread.detachNewThread {
            let result = LiveSelfTest.run(options: options)
            let code = write(result, to: req.outputPath)
            fflush(stdout)
            DispatchQueue.main.async { exit(code) }
        }
        // Keep the main run loop (and main queue) serviced until the worker exits the process. The timer keeps the
        // loop from returning immediately when no other source is attached.
        let keepAlive = Timer(timeInterval: 1, repeats: true) { _ in }
        RunLoop.main.add(keepAlive, forMode: .default)
        while true { _ = RunLoop.main.run(mode: .default, before: .distantFuture) }
    }
}
