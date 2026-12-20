import Foundation
import RTCore
import RTEngine
import RTHost
import RTMeasure
import RTProfile
import XCTest
@testable import RTAppKit

// Fakes for every AppEnvironment seam. None of them touches Core Audio, TCC, the network,
// the real Trash or ~/Library.

/// Mimics `CorrectionEngine` + attached `ProfileResolver`: the resolver is consulted before audio
/// "starts" on every new output and again on every store change.
final class FakeEngine: EngineControlling, @unchecked Sendable {
    private let lock = NSRecursiveLock()
    private var _status = EngineStatus.stopped
    private var _bypass = false
    private var resolver: ProfileResolver?
    private var storeToken: UUID?
    private var continuations: [UUID: AsyncStream<EngineStatus>.Continuation] = [:]
    private var output: OutputIdentity?

    /// What the next start() does.
    var startFailure: EngineFailure?
    private(set) var startCount = 0
    private(set) var stopCount = 0
    /// Profiles applied to the "renderer", in order (nil = flat).
    private(set) var appliedProfiles: [UUID?] = []
    /// The profiles as rendered (resolver's `renderTransform` applied, T35), in order.
    private(set) var renderedProfiles: [Profile?] = []
    private(set) var auditions: [StereoEQ?] = []
    private(set) var endAuditionCount = 0
    /// Effects handed to the engine, in order.
    private(set) var installedEffects: [OutputEffects?] = []
    func installEffects(_ effects: OutputEffects?) { lock.withLock { installedEffects.append(effects) } }
    /// T75: `resetOutputLoudness()` calls.
    private(set) var loudnessResets = 0
    func resetOutputLoudness() { lock.withLock { loudnessResets += 1 } }

    init(output: OutputIdentity?) { self.output = output }

    var status: EngineStatus { lock.withLock { _status } }

    func start() throws {
        lock.withLock { startCount += 1 }
        if let f = startFailure {
            setStatus { $0.phase = .failed(f) }
            throw f
        }
        setStatus { $0.phase = .running; $0.output = self.lock.withLock { self.output }; $0.sampleRate = 48_000 }
        resolveAndApply()
    }

    func stop() {
        lock.withLock { stopCount += 1 }
        setStatus { $0 = EngineStatus(phase: .stopped, bypassed: $0.bypassed) }
    }

    var bypass: Bool {
        get { lock.withLock { _bypass } }
        set { lock.withLock { _bypass = newValue }; setStatus { $0.bypassed = newValue } }
    }

    func attach(resolver: ProfileResolver) {
        lock.withLock { self.resolver = resolver }
        let t = resolver.store.addObserver { [weak self] _ in self?.resolveAndApply() }
        lock.withLock { storeToken = t }
    }

    func audition(_ eq: StereoEQ?, profileID: UUID?) throws { lock.withLock { auditions.append(eq) } }
    func endAudition() { lock.withLock { endAuditionCount += 1 }; resolveAndApply() }

    func statusUpdates() -> AsyncStream<EngineStatus> {
        AsyncStream { cont in
            let id = UUID()
            let s = lock.withLock { () -> EngineStatus in continuations[id] = cont; return _status }
            cont.yield(s)
            cont.onTermination = { [weak self] _ in self?.lock.withLock { _ = self?.continuations.removeValue(forKey: id) } }
        }
    }

    /// Simulates the default output (or its data source) changing while running.
    func simulateOutputChange(_ o: OutputIdentity?) {
        lock.withLock { output = o }
        guard status.phase == .running else { return }
        setStatus { $0.output = o }
        resolveAndApply()
    }

    private func resolveAndApply() {
        let (r, out, running) = lock.withLock { (resolver, output, _status.phase == .running) }
        guard running, let r, let out else { return }
        let d = r.resolve(out.resolverOutput)
        let rendered = r.renderProfile(d.profile)   // T35: what a CorrectionEngine gets from the resolver's provider
        lock.withLock { appliedProfiles.append(d.profile?.id); renderedProfiles.append(rendered) }
        setStatus { $0.activeProfileID = d.profile?.id; $0.bypassed = self.lock.withLock { self._bypass } || d.bypassed }
    }

    /// Simulates the engine changing state by itself (device lost, automatic restart).
    func simulate(phase: EnginePhase) { setStatus { $0.phase = phase } }

    private func setStatus(_ body: (inout EngineStatus) -> Void) {
        let (s, conts): (EngineStatus, [AsyncStream<EngineStatus>.Continuation]) = lock.withLock {
            body(&_status); return (_status, Array(continuations.values))
        }
        for c in conts { c.yield(s) }
    }

    var lastApplied: UUID?? { lock.withLock { appliedProfiles.last } }
}

final class FakeDevices: AudioDeviceProviding, @unchecked Sendable {
    private let lock = NSLock()
    private var _devices: [DeviceSummary]
    private var conts: [UUID: AsyncStream<Void>.Continuation] = [:]

    init(_ devices: [DeviceSummary]) { _devices = devices }

    func devices() -> [DeviceSummary] { lock.withLock { _devices } }
    func defaultOutput() -> DeviceSummary? { lock.withLock { _devices.first(where: \.isDefaultOutput) } }
    func changes() -> AsyncStream<Void> {
        AsyncStream { cont in
            let id = UUID()
            lock.withLock { conts[id] = cont }
            cont.onTermination = { [weak self] _ in self?.lock.withLock { _ = self?.conts.removeValue(forKey: id) } }
        }
    }

    func set(_ devices: [DeviceSummary]) {
        let cs = lock.withLock { _devices = devices; return Array(conts.values) }
        for c in cs { c.yield(()) }
    }
}

/// Simulated measurement chain: output → (optional room-mode filter) → gain → input, plus noise.
final class FakeAudioRunner: MeasurementAudioRunning, @unchecked Sendable {
    enum Behaviour {
        /// Loopback with `gainDB` (applied after the ceiling guard), optional resonance and noise.
        case loopback(gainDB: Double, noiseDBFS: Double?, roomMode: PEQFilter?)
        /// Input clips (recording slammed to full scale).
        case clipping
        /// Only noise reaches the input.
        case noiseOnly(dBFS: Double)
        case fail(Error)
    }

    private let lock = NSLock()
    var behaviour: Behaviour
    /// T23: per-output-channel "speakers" for `.loopback` (extra gain dB, optional resonance). When non-empty,
    /// the mic hears the acoustic sum of the driven channels listed here (channels not listed are silent,
    /// e.g. a loopback output); when empty, every request is one speaker as before.
    var speakers: [Int: (gainDB: Double, mode: PEQFilter?)] = [:]
    /// T26: per-input-channel "capsules" for `.loopback`. A requested input channel listed here records the acoustic
    /// signal (the mic path, latency and noise included) through these filters, so two mics (or a swapped mic) can be
    /// told apart; unlisted channels behave as before (first row = mic, others = electrical loopback).
    var inputCapsules: [Int: [PEQFilter]] = [:]
    private(set) var requests: [PlayRecordRequest] = []
    private(set) var signals: [[Float]] = []

    init(_ behaviour: Behaviour) { self.behaviour = behaviour }

    var callCount: Int { lock.withLock { requests.count } }

    func playRecord(_ request: PlayRecordRequest, signal: [Float]) async throws -> RecordedTake {
        let (b, spk, capsules): (Behaviour, [Int: (gainDB: Double, mode: PEQFilter?)], [Int: [PEQFilter]]) = lock.withLock {
            requests.append(request); signals.append(signal); return (behaviour, speakers, inputCapsules)
        }
        // PlayRecordSession's ceiling guard.
        let ceiling = Float(pow(10, request.maxOutputGainDB / 20))
        let peak = signal.reduce(Float(0)) { max($0, abs($1)) }
        let scale: Float = peak > ceiling ? ceiling / peak : 1
        let n = signal.count + Int(request.tailSeconds * request.sampleRate)
        var rng = SeededRandom(seed: UInt64(signal.count))
        func noise(_ db: Double) -> [Float] {
            let a = Float(pow(10, db / 20))
            return (0..<n).map { _ in a * Float(rng.nextGaussian()) }
        }
        var mic: [Float]
        switch b {
        case .fail(let e): throw e
        case .clipping:
            mic = (0..<n).map { i in i < signal.count ? (signal[i] >= 0 ? 1 : -1) : 0 }
        case .noiseOnly(let db):
            mic = noise(db)
        case let .loopback(gainDB, noiseDB, mode):
            let g = Float(pow(10, gainDB / 20)) * scale
            var x = [Array(signal.map { $0 * g }) + [Float](repeating: 0, count: n - signal.count)]
            if let mode {
                BiquadProcessor(channelCount: 1, filters: [mode], preampDB: 0, sampleRate: request.sampleRate).process(&x)
            }
            if !spk.isEmpty {
                var sum = [Float](repeating: 0, count: n)
                for c in request.outputChannels {
                    guard let s = spk[c] else { continue }
                    var y = [x[0].map { $0 * Float(pow(10, s.gainDB / 20)) }]
                    if let m = s.mode { BiquadProcessor(channelCount: 1, filters: [m], preampDB: 0, sampleRate: request.sampleRate).process(&y) }
                    for i in 0..<n { sum[i] += y[0][i] }
                }
                x = [sum]
            }
            // 48-sample latency.
            mic = [Float](repeating: 0, count: 48) + x[0].prefix(n - 48)
            if let noiseDB { let nz = noise(noiseDB); for i in 0..<n { mic[i] += nz[i] } }
        }
        var rows = [mic]
        if request.inputChannels.count > 1 {
            // Loopback reference channel: the scaled signal, no latency beyond the device's.
            rows.append(signal.map { $0 * scale } + [Float](repeating: 0, count: n - signal.count))
        }
        if case .loopback = b, !capsules.isEmpty {
            for (k, c) in request.inputChannels.enumerated() where k < rows.count {
                guard let filters = capsules[c] else { continue }
                var y = [mic]
                if !filters.isEmpty { BiquadProcessor(channelCount: 1, filters: filters, preampDB: 0, sampleRate: request.sampleRate).process(&y) }
                rows[k] = y[0]
            }
        }
        return RecordedTake(recording: rows, sampleRate: request.sampleRate, appliedGainDB: Double(20 * log10(scale)))
    }
}

struct SeededRandom {
    var state: UInt64
    init(seed: UInt64) { state = seed &+ 0x9E37_79B9_7F4A_7C15 }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
    mutating func nextUniform() -> Double { Double(next() >> 11) / Double(1 << 53) }
    mutating func nextGaussian() -> Double {
        let u1 = max(nextUniform(), 1e-12), u2 = nextUniform()
        return (-2 * log(u1)).squareRoot() * cos(2 * .pi * u2)
    }
}

struct FakePermissions: PermissionProviding {
    var mic: PermissionState = .granted
    var grantOnRequest = true
    func microphone() -> PermissionState { mic }
    func systemAudioRecording() -> PermissionState { .unknown }
    func requestMicrophone() async -> Bool { grantOnRequest }
}

/// "Trash" that moves files into a scratch folder.
final class FakeTrash: FileTrashing, @unchecked Sendable {
    let directory: URL
    private let lock = NSLock()
    private(set) var trashed: [URL] = []
    init(directory: URL) { self.directory = directory }
    func trash(_ url: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let dest = directory.appendingPathComponent(UUID().uuidString + "-" + url.lastPathComponent)
        try FileManager.default.moveItem(at: url, to: dest)
        lock.withLock { trashed.append(url) }
    }
}

final class FakeLoginItem: LoginItemControlling, @unchecked Sendable {
    var outcome: LoginItemOutcome = .deferred(reason: "dev")
    private(set) var calls: [Bool] = []
    func setEnabled(_ on: Bool) throws -> LoginItemOutcome { calls.append(on); return outcome }
}

final class FakeURLOpener: URLOpening, @unchecked Sendable {
    private(set) var opened: [URL] = []
    func open(_ url: URL) { opened.append(url) }
}

/// In-memory AutoEq transport (routes by URL; can go offline).
final class FakeAutoEqTransport: AutoEqTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var routes: [String: Data] = [:]
    var offline = false
    private(set) var requestCount = 0
    func set(_ url: URL, text: String) { lock.withLock { routes[url.absoluteString] = Data(text.utf8) } }
    func send(_ request: AutoEqHTTPRequest) async throws -> AutoEqHTTPResponse {
        let (off, body): (Bool, Data?) = lock.withLock { requestCount += 1; return (offline, routes[request.url.absoluteString]) }
        if off { throw URLError(.notConnectedToInternet) }
        guard let body else { return AutoEqHTTPResponse(statusCode: 404, body: Data("404".utf8)) }
        return AutoEqHTTPResponse(statusCode: 200, body: body)
    }
}

// MARK: - Harness

enum Devices {
    static let speakers = DeviceSummary(uid: "usb-iface", name: "Test Interface", transport: "usb", isVirtual: false,
                                        inputChannels: 2, outputChannels: 2, sampleRate: 48_000,
                                        isDefaultOutput: true, isDefaultInput: true)
    static let builtInSpeakers = DeviceSummary(uid: "BuiltInSpeakerDevice", name: "MacBook Speakers", transport: "builtIn",
                                               outputChannels: 2, sampleRate: 48_000, outputDataSource: "Internal Speakers")
    static let virtualLoop = DeviceSummary(uid: "virtual-loop", name: "Virtual Loop", transport: "virtual", isVirtual: true,
                                           inputChannels: 8, outputChannels: 8, sampleRate: 48_000)
    static let otherRateMic = DeviceSummary(uid: "mic-44k", name: "USB Mic 44k", transport: "usb",
                                            inputChannels: 1, outputChannels: 0, sampleRate: 44_100)
}

struct Harness {
    let root: URL
    let paths: AppPaths
    let engine: FakeEngine
    let devices: FakeDevices
    let audio: FakeAudioRunner
    let trash: FakeTrash
    let loginItem: FakeLoginItem
    let urls: FakeURLOpener
    let transport: FakeAutoEqTransport
    var permissions: FakePermissions
    var flags: AppLaunchFlags
    /// Host-feature seams (effects, sidetone, processed mic, default input, input meter); inert by default.
    var host: HostServices = .inert()

    init(devices: [DeviceSummary] = [Devices.speakers, Devices.virtualLoop, Devices.builtInSpeakers],
         audio: FakeAudioRunner.Behaviour = .loopback(gainDB: -10, noiseDBFS: -90, roomMode: nil),
         root: URL? = nil, safeMode: Bool = false) throws {
        let r = root ?? FileManager.default.temporaryDirectory.appendingPathComponent("RTAppKitTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: r, withIntermediateDirectories: true)
        self.root = r
        paths = AppPaths(support: r.appendingPathComponent("Support", isDirectory: true))
        let defaultOut = devices.first(where: \.isDefaultOutput)?.outputIdentity
        engine = FakeEngine(output: defaultOut)
        self.devices = FakeDevices(devices)
        self.audio = FakeAudioRunner(audio)
        trash = FakeTrash(directory: r.appendingPathComponent("Trash", isDirectory: true))
        loginItem = FakeLoginItem()
        urls = FakeURLOpener()
        transport = FakeAutoEqTransport()
        permissions = FakePermissions()
        flags = AppLaunchFlags(safeMode: safeMode)
    }

    var environment: AppEnvironment {
        AppEnvironment(paths: paths, flags: flags, engine: engine, devices: devices, audio: audio,
                       permissions: permissions, trash: trash, loginItem: loginItem, urlOpener: urls,
                       autoEqTransport: transport, now: { Date(timeIntervalSince1970: 1_900_000_000) }, host: host)
    }

    @MainActor
    func makeApp(launch: Bool = true) async -> AppModel {
        let app = AppModel(environment: environment)
        if launch { await app.launch() }
        return app
    }

    func cleanup() { try? FileManager.default.removeItem(at: root) }
}

/// Polls `condition` on the main actor until true or timeout.
@MainActor
func waitUntil(timeout: TimeInterval = 3, file: StaticString = #filePath, line: UInt = #line,
               _ condition: @MainActor () -> Bool) async {
    let deadline = Date().addingTimeInterval(timeout)
    while !condition() {
        if Date() > deadline { XCTFail("timed out waiting for condition", file: file, line: line); return }
        try? await Task.sleep(nanoseconds: 10_000_000)
    }
}

/// A simple measured-looking profile.
func sampleProfile(name: String = "Room fix", kind: Profile.Kind = .speakers) -> Profile {
    Profile(name: name, kind: kind, filters: [PEQFilter(kind: .peaking, frequency: 100, gainDB: -6, q: 4)], preampDB: -0.5)
}
