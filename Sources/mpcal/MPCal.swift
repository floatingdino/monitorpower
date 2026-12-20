import ArgumentParser
import Foundation

/// `mpcal`: MonitorPower calibration CLI.
@main
struct MPCal: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "mpcal",
        abstract: "MonitorPower calibration CLI: measure, fit to a target, manage per-device EQ profiles.",
        discussion: """
        Typical room workflow:
          mpcal devices --outputs
          mpcal measure --output Wing --out-channel 0 --input Wing \\
            --in-channel 0 --level -40 --save m1.json
          mpcal fit --measurement m1.json --target room.harman-style \\
            --save-profile --name Desk
          mpcal verify --measurement m1.json --target room.harman-style \\
            --profile Desk
          mpcal profile assign Desk --device "Scarlett 2i4 USB"

        Every command accepts --json (one JSON document on stdout; notes and warnings on \
        stderr) and --store <dir> (profiles, assignments and imported targets; default \
        $MPCAL_STORE, else ~/Library/Application Support/MonitorPower).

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
        let code = MPCalRunner.run(Array(CommandLine.arguments.dropFirst()), console: .standard)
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
        let code = MPCalRunner.execute(self, console: .standard)
        if code != 0 { throw ExitCode(code) }
    }

    var context: CalContext { CalContext(global: global) }
}

/// Parses and executes an argument vector, reporting errors and returning the exit status.
/// Tests drive the whole CLI through this with a capturing console.
enum MPCalRunner {
    static func run(_ arguments: [String], console: Console) -> Int32 {
        do {
            var command = try MPCal.parseAsRoot(arguments)
            if let cal = command as? CalCommand { return execute(cal, console: console) }
            // Built-in `help`, `--help` and command groups: their run() throws a CleanExit with the help text.
            try command.run()
            return 0
        } catch {
            return reportParseError(error, arguments: arguments, console: console)
        }
    }

    private static func reportParseError(_ error: Error, arguments: [String], console: Console) -> Int32 {
        let code = MPCal.exitCode(for: error)
        let message = MPCal.fullMessage(for: error)
        if code == .success {
            if !message.isEmpty { console.out(message) }
        } else if arguments.contains("--json") {
            report(CLIError(code: "usage", message: MPCal.message(for: error), exitCode: code.rawValue),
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
            return MPCalExit.usage
        } catch {
            report(.failure("\(error.localizedDescription)"), json: json, console: console)
            return MPCalExit.failure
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
