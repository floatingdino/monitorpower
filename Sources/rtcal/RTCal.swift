import ArgumentParser
import Foundation
import RTProfile

/// `rtcal`: Roomtone calibration CLI.
@main
struct RTCal: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "rtcal",
        abstract: "Roomtone calibration CLI: measure, fit to a target, manage per-device EQ profiles.",
        discussion: """
        Typical room workflow:
          rtcal devices --outputs
          rtcal measure --output Wing --out-channel 0 --input Wing \\
            --in-channel 0 --level -40 --save m1.json
          rtcal fit --measurement m1.json --target room.harman-style \\
            --save-profile --name Desk
          rtcal verify --measurement m1.json --target room.harman-style \\
            --profile Desk
          rtcal profile assign Desk --device "Scarlett 2i4 USB"

        Every command accepts --json (one JSON document on stdout; notes and warnings on \
        stderr) and --store <dir> (profiles, assignments and imported targets; default \
        $RTCAL_STORE, else ~/Library/Application Support/Roomtone).

        Channels are 0-based device channel indices. Errors go to stderr. Exit codes: 0 success, \
        1 failure, 3 refused for audio safety, 4 verification failed, 64 usage error.

        Audio safety: measure plays only on virtual devices unless --allow-physical-output is \
        given, always needs an explicit --level (dBFS, at most -6), and announces what it will \
        play before playing. No command changes system default devices, volumes or sample rates.
        """,
        version: "0.1.0",
        subcommands: [
            DevicesCommand.self, TargetsCommand.self, MeasureCommand.self, AnalyzeCommand.self,
            AverageCommand.self, FitCommand.self, ProfileCommand.self, VerifyCommand.self,
            MicCalCommand.self, HistoryCommand.self, SubCommand.self,
        ])

    static func main() {
        // Data saved before the rename from MonitorPower moves over once (never from tests, which use RTCalRunner).
        ProfileStore.migrateLegacyDirectoryIfNeeded()
        let code = RTCalRunner.run(Array(CommandLine.arguments.dropFirst()), console: .standard)
        Foundation.exit(code)
    }
}

/// A leaf command whose logic runs against an injectable console.
protocol CalCommand: ParsableCommand {
    var global: GlobalOptions { get }
    func execute(_ io: CommandIO) throws
}

extension CalCommand {
    mutating func run() throws {
        let code = RTCalRunner.execute(self, console: .standard)
        if code != 0 { throw ExitCode(code) }
    }

    var context: CalContext { CalContext(global: global) }
}

/// Parses and executes an argument vector, reporting errors and returning the exit status.
/// Tests drive the whole CLI through this with a capturing console.
enum RTCalRunner {
    static func run(_ arguments: [String], console: Console) -> Int32 {
        do {
            var command = try RTCal.parseAsRoot(arguments)
            if let cal = command as? CalCommand { return execute(cal, console: console) }
            // Built-in `help`, `--help` and command groups: their run() throws a CleanExit with the help text.
            try command.run()
            return 0
        } catch {
            return reportParseError(error, arguments: arguments, console: console)
        }
    }

    private static func reportParseError(_ error: Error, arguments: [String], console: Console) -> Int32 {
        let code = RTCal.exitCode(for: error)
        let message = RTCal.fullMessage(for: error)
        if code == .success {
            if !message.isEmpty { console.out(message) }
        } else if arguments.contains("--json") {
            report(CLIError(code: "usage", message: RTCal.message(for: error), exitCode: code.rawValue),
                   json: true, console: console)
        } else {
            console.err(message)
        }
        return code.rawValue
    }

    static func execute(_ command: CalCommand, console: Console) -> Int32 {
        let json = command.global.json
        do {
            try command.execute(CommandIO(console: console, json: json))
            return 0
        } catch let e as CLIError {
            report(e, json: json, console: console)
            return e.exitCode
        } catch let e as ExitCode {
            return e.rawValue
        } catch let e as ValidationError {
            report(.usage(e.message), json: json, console: console)
            return RTCalExit.usage
        } catch {
            report(.failure("\(error.localizedDescription)"), json: json, console: console)
            return RTCalExit.failure
        }
    }

    static func report(_ error: CLIError, json: Bool, console: Console) {
        if json {
            struct Envelope: Encodable { var error: CLIErrorBody }
            struct CLIErrorBody: Encodable { var code: String; var message: String; var exitCode: Int32 }
            let body = Envelope(error: CLIErrorBody(code: error.code, message: error.message, exitCode: error.exitCode))
            console.err((try? CalJSON.string(body)) ?? "{\"error\":{\"message\":\"\(error.message)\"}}")
        } else {
            console.err("Error: \(error.message)")
        }
    }
}
