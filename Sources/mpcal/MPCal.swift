import ArgumentParser

@main
struct MPCal: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "mpcal", abstract: "MonitorPower calibration CLI")
}
