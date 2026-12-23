import Foundation
import RTAudio
import RTCore
import RTEngine
import RTHost
import RTProfile

// Sample data for offscreen previews (`--render-previews`). Every service here is in-memory: nothing touches
// Core Audio I/O, TCC, the network, the real Trash or ~/Library. Device, plug-in and headphone names are invented.

/// A running engine with a plausible status and output level.
final class PreviewEngine: EngineControlling, @unchecked Sendable {
    private let lock = NSLock()
    private var _status = EngineStatus.stopped
    private var _bypass = false
    let output: OutputIdentity

    init(output: OutputIdentity) { self.output = output }

    func start() throws {
        lock.withLock {
            _status = EngineStatus(phase: .running, output: output, sampleRate: 48_000, cycles: 120_000, callbackLoad: 0.004,
                                   limitedFrames: 0, bufferFrames: 256, addedLatencyFrames: 512 + 96, restarts: 1,
                                   outputPeakDBFS: -14.2, outputRMSDBFS: -23.5, effectsActive: true, effectsLatencyFrames: 96)
            _status.outputLoudness = OutputLoudness(momentaryLUFS: -19.8, shortTermLUFS: -20.6, integratedLUFS: -21.4,
                                                    integrationSeconds: 154)
            _status.outputTruePeakDBTP = -13.8   // T76
        }
    }
    func stop() { lock.withLock { _status = .stopped } }
    var bypass: Bool {
        get { lock.withLock { _bypass } }
        set { lock.withLock { _bypass = newValue; _status.bypassed = newValue } }
    }
    func attach(resolver: ProfileResolver) {}
    func audition(_ eq: StereoEQ?, profileID: UUID?) throws {}
    func endAudition() {}
    /// T75: the integration restarts (no value until a block was measured).
    func resetOutputLoudness() { lock.withLock { _status.outputLoudness?.integratedLUFS = nil; _status.outputLoudness?.integrationSeconds = 0 } }
    var status: EngineStatus { lock.withLock { _status } }
    func statusUpdates() -> AsyncStream<EngineStatus> { let s = status; return AsyncStream { $0.yield(s) } }
    /// T56: a synthetic music-like spectrum while "running".
    func outputSpectrum(bandsPerOctave: Int) -> SpectrumSnapshot? {
        status.isRunning ? .synthetic(bandsPerOctave: bandsPerOctave, time: Date().timeIntervalSinceReferenceDate) : nil
    }
}

final class PreviewDevices: AudioDeviceProviding, @unchecked Sendable {
    static let interface = DeviceSummary(uid: "preview.interface", name: "Studio Interface 2i4", transport: "usb",
                                         inputChannels: 2, outputChannels: 4, sampleRate: 48_000,
                                         isDefaultOutput: true, isDefaultInput: true)
    static let laptop = DeviceSummary(uid: "preview.builtin", name: "MacBook Pro Speakers", transport: "builtIn",
                                      outputChannels: 2, sampleRate: 48_000, outputDataSource: "Headphones")
    static let loop = DeviceSummary(uid: "preview.loop", name: "Virtual Loop", transport: "virtual", isVirtual: true,
                                    inputChannels: 8, outputChannels: 8, sampleRate: 48_000)
    func devices() -> [DeviceSummary] { [Self.interface, Self.laptop, Self.loop] }
    func defaultOutput() -> DeviceSummary? { Self.interface }
    func changes() -> AsyncStream<Void> { AsyncStream { _ in } }
}

/// A small simulated room: two modes and a treble droop, −14 dB loop gain, 60-sample delay, light noise.
/// Output 3 (channel 2) played without output 2 is a second, slightly quieter speaker with its bass mode
/// elsewhere (the left/right previews). Output 4 (channel 3) on its own is a subwoofer (SB10): louder, low-passed, 2.5 ms
/// farther away.
struct PreviewAudioRunner: MeasurementAudioRunning {
    func playRecord(_ r: PlayRecordRequest, signal: [Float]) async throws -> RecordedTake {
        let secondSpeaker = r.outputChannels.contains(2) && !r.outputChannels.contains(1)
        let subwoofer = r.outputChannels.contains(3) && !r.outputChannels.contains(1) && !r.outputChannels.contains(2)
        let ceiling = Float(pow(10, r.maxOutputGainDB / 20))
        let peak = signal.reduce(Float(0)) { max($0, abs($1)) }
        let scale: Float = peak > ceiling ? ceiling / peak : 1
        let n = signal.count + Int(r.tailSeconds * r.sampleRate)
        let g: Float = subwoofer ? 0.32 : (secondSpeaker ? 0.17 : 0.2)
        var x = [signal.map { $0 * scale * g } + [Float](repeating: 0, count: n - signal.count)]
        let room = [PEQFilter(kind: .peaking, frequency: secondSpeaker ? 72 : 55, gainDB: 9, q: 5),
                    PEQFilter(kind: .peaking, frequency: secondSpeaker ? 180 : 140, gainDB: -7, q: 3),
                    PEQFilter(kind: .peaking, frequency: 2_500, gainDB: 2.5, q: 1.2), PEQFilter(kind: .highShelf, frequency: 9_000, gainDB: -3, q: 0.7),
                    PEQFilter(kind: .highPass, frequency: 45, gainDB: 0, q: 0.7)]
        let subRoom = [PEQFilter(kind: .peaking, frequency: 38, gainDB: 7, q: 4), PEQFilter(kind: .peaking, frequency: 63, gainDB: -5, q: 3),
                       PEQFilter(kind: .highPass, frequency: 24, gainDB: 0, q: 0.7), PEQFilter(kind: .lowPass, frequency: 220, gainDB: 0, q: 0.7)]
        BiquadProcessor(channelCount: 1, filters: subwoofer ? subRoom : room, preampDB: 0, sampleRate: r.sampleRate).process(&x)
        var state: UInt64 = 0x1234_5678
        let delay = subwoofer ? 180 : 60
        var mic = [Float](repeating: 0, count: delay) + x[0].prefix(n - delay)
        for i in 0..<n {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            mic[i] += Float(Double(state >> 11) / Double(1 << 53) * 2 - 1) * 0.0002
        }
        var rows = [mic]
        if r.inputChannels.count > 1 { rows.append(signal.map { $0 * scale } + [Float](repeating: 0, count: n - signal.count)) }
        return RecordedTake(recording: rows, sampleRate: r.sampleRate, appliedGainDB: Double(20 * log10(scale)))
    }
}

struct PreviewPermissions: PermissionProviding {
    func microphone() -> PermissionState { .granted }
    func systemAudioRecording() -> PermissionState { .unknown }
    func requestMicrophone() async -> Bool { true }
}

struct PreviewTrash: FileTrashing {
    let directory: URL
    func trash(_ url: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: url, to: directory.appendingPathComponent(UUID().uuidString + url.lastPathComponent))
    }
}

struct PreviewLoginItem: LoginItemControlling {
    func setEnabled(_ on: Bool) throws -> LoginItemOutcome { .deferred(reason: "preview") }
}

struct PreviewURLOpener: URLOpening { func open(_ url: URL) {} }

/// Serves a tiny invented AutoEq index and one result from memory.
final class PreviewAutoEqTransport: AutoEqTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var routes: [String: Data] = [:]
    func set(_ url: URL, text: String) { lock.withLock { routes[url.absoluteString] = Data(text.utf8) } }
    func send(_ request: AutoEqHTTPRequest) async throws -> AutoEqHTTPResponse {
        guard let body = lock.withLock({ routes[request.url.absoluteString] }) else {
            return AutoEqHTTPResponse(statusCode: 404, body: Data("404".utf8))
        }
        return AutoEqHTTPResponse(statusCode: 200, body: body)
    }

    static let index = """
    # Index
    - [Acme Studio 100](./oratory1990/over-ear/Acme%20Studio%20100) by oratory1990
    - [Acme Studio 100](./crinacle/GRAS%2043AG-7%20over-ear/Acme%20Studio%20100) by crinacle on GRAS 43AG-7
    - [Acme Studio 200 Pro](./Rtings/HMS%20II.3%20over-ear/Acme%20Studio%20200%20Pro) by Rtings on HMS II.3
    - [Acme Buds Air](./Zeta%20Labs/in-ear/Acme%20Buds%20Air) by Zeta Labs
    - [Bravo Buds](./Zeta%20Labs/in-ear/Bravo%20Buds) by Zeta Labs
    """
    static let peq = """
    Preamp: -6.1 dB
    Filter 1: ON LSC Fc 105 Hz Gain 5.5 dB Q 0.70
    Filter 2: ON PK Fc 180 Hz Gain -2.4 dB Q 0.80
    Filter 3: ON PK Fc 1400 Hz Gain 1.8 dB Q 1.40
    Filter 4: ON PK Fc 3200 Hz Gain 3.0 dB Q 2.00
    Filter 5: ON PK Fc 6100 Hz Gain -4.2 dB Q 3.50
    Filter 6: ON HSC Fc 10000 Hz Gain -2.5 dB Q 0.70
    """
    static var csv: String {
        var lines = ["frequency,raw,smoothed,error,error_smoothed,equalization,parametric_eq,fixed_band_eq,equalized_raw,equalized_smoothed,target"]
        var f = 20.0
        while f <= 20_000 {
            let l = log2(f / 1000)
            let target = 5 / (1 + pow(f / 105, 2)) + (f > 1000 ? 4 * sin(min(1, (l) / 2) * .pi) : 0) - (f > 8000 ? 3 * (log2(f / 8000)) : 0)
            let raw = target - 4 / (1 + pow(f / 90, 2)) + 3 * exp(-pow(log2(f / 6000) * 3, 2)) - 2 * exp(-pow(log2(f / 180) * 2, 2))
            let eq = target - raw
            lines.append(String(format: "%.2f,%.2f,%.2f,%.2f,%.2f,%.2f,%.2f,0,%.2f,%.2f,%.2f", f, raw, raw, raw - target, raw - target, eq, eq, target, target, target))
            f *= pow(2, 1.0 / 12)
        }
        return lines.joined(separator: "\n")
    }
}

/// Sidetone fake: "on", 5.3 ms, headphones on the built-in output.
final class PreviewSidetone: SidetoneControlling {
    private(set) var policy: LoudspeakerPolicy
    private(set) var state: Sidetone.State = .off
    var isRunning: Bool { state != .off }
    var isMuted = false { didSet { state = isMuted ? .muted : (isRunning ? .on : .off) } }
    var gainDB: Double = -20
    var highPassHz: Double? = 100
    init(policy: LoudspeakerPolicy) { self.policy = policy }
    var latencyReadout: Sidetone.LatencyReadout? { isRunning ? .init(milliseconds: 5.3, frames: 256, guidance: nil) : nil }
    func setPolicy(_ p: LoudspeakerPolicy) { policy = p }
    func currentOutputTraits() -> OutputDeviceTraits? {
        OutputDeviceTraits(uid: PreviewDevices.laptop.uid, name: PreviewDevices.laptop.name, transport: .builtIn, dataSourceName: "Headphones")
    }
    func evaluateCurrentOutput() -> LoudspeakerPolicy.Verdict? { currentOutputTraits().map(policy.evaluate) }
    func start() throws { state = .on }
    func stop() { state = .off }
    func addStateHandler(_ h: @escaping @Sendable (Sidetone.State) -> Void) -> UUID { UUID() }
}

struct PreviewSidetoneProvider: SidetoneProviding {
    func makeSidetone(settings: Sidetone.Settings, policy: LoudspeakerPolicy) -> SidetoneControlling { PreviewSidetone(policy: policy) }
}

final class PreviewProcessedMic: ProcessedMicHosting, @unchecked Sendable {
    private let lock = NSLock()
    private var running = false
    var isDriverInstalled: Bool { true }
    var isRunning: Bool { lock.withLock { running } }
    func start(inputUID: String, channels: [Int], chain: PluginChainState?) throws { lock.withLock { running = true } }
    func stop() { lock.withLock { running = false } }
    var latencyMilliseconds: Double? { isRunning ? 5.3 : nil }
}

final class PreviewDefaultInput: DefaultInputSwitching, @unchecked Sendable {
    private let lock = NSLock()
    private var uid: String? = PreviewDevices.interface.uid
    func defaultInputUID() -> String? { lock.withLock { uid } }
    func setDefaultInput(uid: String) throws { lock.withLock { self.uid = uid } }
}

final class PreviewMeter: InputMeterControlling {
    let channels: Int
    init(channels: Int) { self.channels = channels }
    func start() throws {}
    func stop() {}
    func read() -> [InputLevelMeter.Level] {
        let first = [InputLevelMeter.Level(peakDBFS: -24.5, rmsDBFS: -33.0, clipped: false),
                     InputLevelMeter.Level(peakDBFS: -61, rmsDBFS: -70, clipped: false)]
        // More channels (the Microphones tab's overview, T66): steady invented levels, some silent.
        return (0..<channels).map { c in
            if c < first.count { return first[c] }
            let p = c % 3 == 2 ? InputLevelMeter.floorDB : -12.0 - Double(c * 7 % 23)
            return InputLevelMeter.Level(peakDBFS: p, rmsDBFS: p <= InputLevelMeter.floorDB ? p : p - 9, clipped: false)
        }
    }
}

struct PreviewMetering: InputMetering {
    func makeMeter(deviceUID: String, channels: [Int]) -> InputMeterControlling { PreviewMeter(channels: channels.count) }
}

enum PreviewCatalogue {
    static func descriptor(_ id: PluginIdentifier, _ name: String, _ maker: String, tags: [String]) -> PluginDescriptor {
        PluginDescriptor(identifier: id, name: name, manufacturerName: maker, version: 0x0001_0000, componentFlags: 0,
                         isV3: false, isSandboxSafe: true, canLoadInProcess: true, canLoadOutOfProcess: true,
                         hasCustomView: true, tags: tags, typeName: "Effect")
    }
    static let thirdParty = PluginIdentifier(string: "aufx.excp.Exmp")!
    static let all: [PluginDescriptor] = [
        descriptor(.Apple.nBandEQ, "AUNBandEQ", "Apple", tags: ["EQ"]),
        descriptor(.Apple.graphicEQ, "AUGraphicEQ", "Apple", tags: ["EQ"]),
        descriptor(.Apple.dynamicsProcessor, "AUDynamicsProcessor", "Apple", tags: ["Dynamics"]),
        descriptor(.Apple.peakLimiter, "AUPeakLimiter", "Apple", tags: ["Dynamics"]),
        descriptor(.Apple.delay, "AUDelay", "Apple", tags: ["Delay"]),
        descriptor(thirdParty, "Example Compressor", "Example Audio", tags: ["Dynamics"]),
    ]
}

extension AppEnvironment {
    /// In-memory environment for previews (support data under `root`).
    static func preview(root: URL) -> (AppEnvironment, PreviewAutoEqTransport) {
        let transport = PreviewAutoEqTransport()
        var env = AppEnvironment(
            paths: AppPaths(support: root.appendingPathComponent("Support", isDirectory: true)),
            flags: AppLaunchFlags(safeMode: false),
            engine: PreviewEngine(output: PreviewDevices.interface.outputIdentity),
            devices: PreviewDevices(), audio: PreviewAudioRunner(), permissions: PreviewPermissions(),
            trash: PreviewTrash(directory: root.appendingPathComponent("Trash", isDirectory: true)),
            loginItem: PreviewLoginItem(), urlOpener: PreviewURLOpener(), autoEqTransport: transport,
            now: { Date(timeIntervalSince1970: 1_900_000_000) },
            host: HostServices(effects: InertEffectsHost(catalogue: PreviewCatalogue.all), sidetone: PreviewSidetoneProvider(),
                               processedMic: PreviewProcessedMic(), defaultInput: PreviewDefaultInput(),
                               inputMetering: PreviewMetering(),
                               inputFX: PreviewInputFXHost(outputTraits: InputFXPreviewScenario.outputTraits)))
        env.coverage = StaticCoverageProbe(PreviewCoverage.allCorrected)   // T42: never the live HAL probe
        return (env, transport)
    }
}
