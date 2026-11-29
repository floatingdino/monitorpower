import Foundation
import MPAudio
import MPProfile

/// A Codable, test-constructible snapshot of an audio device (mirrors `MPAudio.AudioDevice`).
struct DeviceInfo: Codable, Equatable {
    var name: String
    var uid: String
    var manufacturer: String
    /// `AudioTransportType` raw value (`usb`, `builtIn`, `virtual`, …).
    var transport: String
    var inputChannels: Int
    var outputChannels: Int
    var sampleRate: Double
    var isDefaultInput: Bool
    var isDefaultOutput: Bool
    var isDefaultSystemOutput: Bool
    var isHidden: Bool
    var outputDataSource: String?
    var inputDataSource: String?

    init(name: String, uid: String, manufacturer: String = "", transport: String, inputChannels: Int,
         outputChannels: Int, sampleRate: Double, isDefaultInput: Bool = false, isDefaultOutput: Bool = false,
         isDefaultSystemOutput: Bool = false, isHidden: Bool = false, outputDataSource: String? = nil,
         inputDataSource: String? = nil) {
        self.name = name; self.uid = uid; self.manufacturer = manufacturer; self.transport = transport
        self.inputChannels = inputChannels; self.outputChannels = outputChannels; self.sampleRate = sampleRate
        self.isDefaultInput = isDefaultInput; self.isDefaultOutput = isDefaultOutput
        self.isDefaultSystemOutput = isDefaultSystemOutput; self.isHidden = isHidden
        self.outputDataSource = outputDataSource; self.inputDataSource = inputDataSource
    }

    init(_ d: AudioDevice) {
        self.init(name: d.name, uid: d.uid, manufacturer: d.manufacturer, transport: d.transportType.rawValue,
                  inputChannels: d.inputChannels, outputChannels: d.outputChannels, sampleRate: d.nominalSampleRate,
                  isDefaultInput: d.isDefaultInput, isDefaultOutput: d.isDefaultOutput,
                  isDefaultSystemOutput: d.isDefaultSystemOutput, isHidden: d.isHidden,
                  outputDataSource: d.outputDataSourceName, inputDataSource: d.inputDataSourceName)
    }

    /// Software device (Wing Simulator, BlackHole…). Only these may be played on without
    /// `--allow-physical-output`. Aggregates count as physical (they may contain real outputs).
    var isVirtual: Bool { transport == AudioTransportType.virtual.rawValue }
    var isPhysical: Bool { !isVirtual }
    var hasInput: Bool { inputChannels > 0 }
    var hasOutput: Bool { outputChannels > 0 }

    private enum CodingKeys: String, CodingKey {
        case name, uid, manufacturer, transport, inputChannels, outputChannels, sampleRate, isDefaultInput,
             isDefaultOutput, isDefaultSystemOutput, isHidden, outputDataSource, inputDataSource, isVirtual
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(name: try c.decode(String.self, forKey: .name), uid: try c.decode(String.self, forKey: .uid),
                  manufacturer: try c.decodeIfPresent(String.self, forKey: .manufacturer) ?? "",
                  transport: try c.decode(String.self, forKey: .transport),
                  inputChannels: try c.decode(Int.self, forKey: .inputChannels),
                  outputChannels: try c.decode(Int.self, forKey: .outputChannels),
                  sampleRate: try c.decode(Double.self, forKey: .sampleRate),
                  isDefaultInput: try c.decodeIfPresent(Bool.self, forKey: .isDefaultInput) ?? false,
                  isDefaultOutput: try c.decodeIfPresent(Bool.self, forKey: .isDefaultOutput) ?? false,
                  isDefaultSystemOutput: try c.decodeIfPresent(Bool.self, forKey: .isDefaultSystemOutput) ?? false,
                  isHidden: try c.decodeIfPresent(Bool.self, forKey: .isHidden) ?? false,
                  outputDataSource: try c.decodeIfPresent(String.self, forKey: .outputDataSource),
                  inputDataSource: try c.decodeIfPresent(String.self, forKey: .inputDataSource))
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(name, forKey: .name); try c.encode(uid, forKey: .uid)
        try c.encode(manufacturer, forKey: .manufacturer); try c.encode(transport, forKey: .transport)
        try c.encode(inputChannels, forKey: .inputChannels); try c.encode(outputChannels, forKey: .outputChannels)
        try c.encode(sampleRate, forKey: .sampleRate)
        try c.encode(isDefaultInput, forKey: .isDefaultInput); try c.encode(isDefaultOutput, forKey: .isDefaultOutput)
        try c.encode(isDefaultSystemOutput, forKey: .isDefaultSystemOutput); try c.encode(isHidden, forKey: .isHidden)
        try c.encodeIfPresent(outputDataSource, forKey: .outputDataSource)
        try c.encodeIfPresent(inputDataSource, forKey: .inputDataSource)
        try c.encode(isVirtual, forKey: .isVirtual)
    }
}

/// Source of the device list (swappable in tests).
protocol DeviceProvider {
    func devices() throws -> [DeviceInfo]
}

/// The real Core Audio device list. Enumeration only; never changes any device state.
struct SystemDeviceProvider: DeviceProvider {
    func devices() throws -> [DeviceInfo] { try AudioDevice.all().map(DeviceInfo.init) }
}

/// What a play+record run returned: a thin wrapper over `MPAudio.PlayRecordResult` (which has a
/// public initialiser since T20, so fakes build real results), kept as the test seam.
struct CapturedAudio {
    var result: PlayRecordResult

    init(_ result: PlayRecordResult) { self.result = result }

    /// Convenience for fakes: a result whose reported round trip is `reportedRoundTripFrames`
    /// (attributed to the output side).
    init(recording: [[Float]], sampleRate: Double, appliedGainDB: Double, reportedRoundTripFrames: Int,
         usedPrivateAggregate: Bool, overloadCount: Int, discontinuityCount: Int) {
        result = PlayRecordResult(
            recording: recording, sampleRate: sampleRate, signalFrames: recording.first?.count ?? 0,
            appliedGainDB: appliedGainDB,
            outputLatency: AudioDevice.Latency(device: reportedRoundTripFrames, safetyOffset: 0, stream: 0, bufferFrames: 0),
            usedPrivateAggregate: usedPrivateAggregate, overloadCount: overloadCount,
            discontinuityCount: discontinuityCount)
    }

    var recording: [[Float]] { result.recording }
    var sampleRate: Double { result.sampleRate }
    var appliedGainDB: Double { result.appliedGainDB }
    var reportedRoundTripFrames: Int { result.reportedRoundTripFrames }
    var usedPrivateAggregate: Bool { result.usedPrivateAggregate }
    var overloadCount: Int { result.overloadCount }
    var discontinuityCount: Int { result.discontinuityCount }
    var isClean: Bool { result.isClean }
}

/// Performs play+record (swappable in tests so the measurement path runs without audio I/O).
protocol AudioRunner {
    func playRecord(_ configuration: PlayRecordSession.Configuration, signal: [Float]) throws -> CapturedAudio
}

/// Real I/O through `MPAudio.PlayRecordSession` (which independently refuses physical outputs
/// unless `allowPhysicalOutput` is set, and caps the peak at `maxOutputGainDB`).
struct SystemAudioRunner: AudioRunner {
    func playRecord(_ configuration: PlayRecordSession.Configuration, signal: [Float]) throws -> CapturedAudio {
        CapturedAudio(try PlayRecordSession(configuration).run(signal: signal))
    }
}

/// Process-wide injection points (tests replace these; production uses the system ones).
enum MPCalEnvironment {
    static var deviceProvider: DeviceProvider = SystemDeviceProvider()
    static var audioRunner: AudioRunner = SystemAudioRunner()
    /// Network access for the AutoEq catalog (tests inject a fake; never the network).
    static var autoEqTransportFactory: () -> AutoEqTransport = { URLSessionAutoEqTransport() }
    /// How `profile delete` disposes of a profile file without `--permanent` (the user's Trash;
    /// tests inject a closure so they never touch it).
    static var trash: ProfileStore.TrashHandler = ProfileStore.systemTrash
}

/// Name/UID lookup over a device list.
enum DeviceResolver {
    enum Direction { case output, input, any }

    /// Finds a device by exact UID, then exact name (case-insensitive), then a unique name substring.
    static func resolve(_ query: String, among devices: [DeviceInfo], direction: Direction) throws -> DeviceInfo {
        let pool = devices.filter {
            switch direction {
            case .output: return $0.hasOutput
            case .input: return $0.hasInput
            case .any: return true
            }
        }
        if let d = pool.first(where: { $0.uid == query }) { return d }
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        let exact = pool.filter { $0.name.lowercased() == q }
        if exact.count == 1 { return exact[0] }
        if exact.count > 1 {
            throw CLIError.usage("Device name \"\(query)\" is ambiguous; use a UID: "
                                 + exact.map { "\($0.name) [\($0.uid)]" }.joined(separator: ", "))
        }
        let partial = pool.filter { $0.name.lowercased().contains(q) }
        if partial.count == 1 { return partial[0] }
        if partial.count > 1 {
            throw CLIError.usage("\"\(query)\" matches several devices; be more specific or use a UID: "
                                 + partial.map { "\($0.name) [\($0.uid)]" }.joined(separator: ", "))
        }
        let kind = direction == .output ? "output " : direction == .input ? "input " : ""
        throw CLIError.notFound("No \(kind)device matches \"\(query)\". Available: "
                                + pool.map { "\($0.name) [\($0.uid)]" }.joined(separator: ", "))
    }
}
