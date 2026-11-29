import ArgumentParser
import Foundation

struct DevicesCommand: CalCommand {
    static let configuration = CommandConfiguration(
        commandName: "devices",
        abstract: "List audio devices (name, UID, channels, sample rate, transport, defaults, data source).",
        discussion: """
        Read-only: enumerating devices never changes defaults, volumes or rates. Use the UID (or a \
        unique name) with measure --output/--input and profile assign --device. Devices whose \
        transport is "virtual" (e.g. Wing Simulator) are the only ones measure will play on without \
        --allow-physical-output.
        """)

    @OptionGroup var global: GlobalOptions

    @Flag(name: .long, help: "Only devices with input channels.") var inputs = false
    @Flag(name: .long, help: "Only devices with output channels.") var outputs = false
    @Flag(name: .long, help: "Include devices the system hides (private aggregates).") var includeHidden = false

    func validate() throws {
        if inputs && outputs { throw ValidationError("--inputs and --outputs are mutually exclusive") }
    }

    struct Output: Encodable { var devices: [DeviceInfo] }

    func list() throws -> [DeviceInfo] {
        try MPCalEnvironment.deviceProvider.devices().filter { d in
            (includeHidden || !d.isHidden) && (!inputs || d.hasInput) && (!outputs || d.hasOutput)
        }
    }

    func execute(_ io: CommandIO) throws {
        let devices = try list()
        try io.emit(Output(devices: devices)) { Self.render(devices) }
    }

    static func render(_ devices: [DeviceInfo]) -> String {
        guard !devices.isEmpty else { return "No devices." }
        let rows = devices.map { d -> [String] in
            var flags: [String] = []
            if d.isDefaultOutput { flags.append("default-out") }
            if d.isDefaultInput { flags.append("default-in") }
            if d.isDefaultSystemOutput { flags.append("system-out") }
            if d.isHidden { flags.append("hidden") }
            let ds = [d.outputDataSource.map { "out: \($0)" }, d.inputDataSource.map { "in: \($0)" }]
                .compactMap { $0 }.joined(separator: ", ")
            return [d.name, d.uid, "\(d.inputChannels)", "\(d.outputChannels)", Fmt.num(d.sampleRate, 0),
                    d.transport, flags.joined(separator: ","), ds]
        }
        return Fmt.table(["NAME", "UID", "IN", "OUT", "RATE", "TRANSPORT", "DEFAULTS", "DATA SOURCE"], rows)
    }
}
