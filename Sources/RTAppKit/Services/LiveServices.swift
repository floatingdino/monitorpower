import AppKit
import AVFoundation
import Foundation
import RTAudio
import RTEngine
import RTHost
import RTProfile
import ServiceManagement

// MARK: - Engine

/// `CorrectionEngine` in product configuration: follow the default output, device-stream tap of
/// every other process on the output's main stream (T49: unity gain; the engine falls back to the
/// global stereo mixdown and reports `tapGainUnknown` when the stream tap can't be used) with
/// `.mutedWhenTapped` (originals are silenced only while our IOProc runs, so if we stop or crash the
/// system falls straight back to normal playback), physical output allowed, 256-frame IO buffer.
/// The engine never changes default devices, volumes or rates.
public final class LiveCorrectionEngine: EngineControlling, @unchecked Sendable {
    public let engine: CorrectionEngine

    public static let productConfiguration = CorrectionEngine.Configuration(
        output: .followDefault, source: .outputDeviceStream(mute: .mutedWhenTapped),
        allowPhysicalOutput: true, ioBufferFrames: 256)

    public init(configuration: CorrectionEngine.Configuration = LiveCorrectionEngine.productConfiguration) {
        engine = CorrectionEngine(configuration: configuration)
    }

    public func start() throws {
        do { try engine.start() } catch let e as CorrectionEngineError { throw EngineFailure(e) }
    }

    public func stop() { engine.stop() }

    public var bypass: Bool {
        get { engine.bypass }
        set { engine.bypass = newValue }
    }

    public func attach(resolver: ProfileResolver) { resolver.attach(to: engine) }

    public func audition(_ eq: StereoEQ?, profileID: UUID?) throws { try engine.apply(eq: eq, profileID: profileID) }

    public func audition(_ eq: StereoEQ?, alignment: ChannelAlignment, profileID: UUID?) throws {
        try engine.apply(eq: eq, alignment: alignment, profileID: profileID)
    }

    public func audition(_ eq: StereoEQ?, alignment: ChannelAlignment, phase: PhaseCorrection?, profileID: UUID?) throws {
        try engine.apply(eq: eq, alignment: alignment, phase: phase, profileID: profileID)
    }

    public func endAudition() { engine.refreshProfile() }

    public var status: EngineStatus { EngineStatus(engine.status) }

    public func statusUpdates() -> AsyncStream<EngineStatus> {
        let e = engine
        return AsyncStream(bufferingPolicy: .bufferingNewest(8)) { cont in
            let t = e.addStatusHandler { cont.yield(EngineStatus($0)) }
            cont.onTermination = { _ in e.removeStatusHandler(t) }
        }
    }

    public func setLevelMatchedBypass(_ on: Bool) { engine.bypassMode = on ? .levelMatched : .bitTransparent }

    /// T56: the engine's lock-free output capture, analysed on the caller's thread.
    public func outputSpectrum(bandsPerOctave: Int) -> SpectrumSnapshot? { engine.outputSpectrum(bandsPerOctave: bandsPerOctave) }
    public func resetOutputLoudness() { engine.resetOutputLoudness() }

    /// Installs the chains through RTEngine's `setInserts` (lock-free hand-off while running).
    public func installEffects(_ effects: OutputEffects?) {
        if let effects { effects.install(into: engine) } else { engine.setInserts(pre: nil, post: nil) }
    }
}

extension EngineFailure {
    /// Maps the engine's error to app terms (device names looked up for messages).
    public init(_ e: CorrectionEngineError) {
        func name(_ uid: String) -> String { AudioDevice.lookup(uid: uid)?.name ?? uid }
        switch e {
        case let .systemAudioPermissionMissing(status, _): self = .permissionMissing(status: status)
        case .noAudioCycles: self = .noAudioCycles
        case .noOutputDevice: self = .noOutputDevice
        case let .outputDeviceNotFound(uid): self = .outputNotFound(uid: uid)
        case let .physicalOutputNotAllowed(_, n): self = .other("Output \(n) refused by the engine's physical-output guard")
        case let .unsupportedOutputDevice(uid, reason): self = .unsupportedOutput(name: name(uid), reason: reason)
        case let .outputDeviceHogged(uid, _): self = .outputHogged(name: name(uid))
        case let .coreAudio(s): self = .other("Core Audio: \(s)")
        case let .invalidConfiguration(s): self = .other(s)
        }
    }
}

extension EngineStatus {
    init(_ s: CorrectionEngine.Status) {
        let phase: EnginePhase
        switch s.phase {
        case .stopped: phase = .stopped
        case .starting: phase = .starting
        case .running: phase = .running
        case .waitingForDevice: phase = .waitingForDevice
        case .failed(let e): phase = .failed(EngineFailure(e))
        }
        self.init(phase: phase,
                  output: s.output.map { OutputIdentity(uid: $0.uid, name: $0.name, dataSource: $0.dataSource, isVirtual: $0.isVirtual) },
                  sampleRate: s.sampleRate, activeProfileID: s.activeProfileID, bypassed: s.bypassed, cycles: s.cycles,
                  callbackLoad: s.callbackLoad, limitedFrames: s.limitedFrames, bufferFrames: s.latency?.bufferFrames,
                  addedLatencyFrames: s.latency?.addedFrames, restarts: s.restarts, lastRebuildReason: s.lastRebuildReason,
                  outputPeakDBFS: s.outputLevel?.maxPeakDBFS, outputRMSDBFS: s.outputLevel?.maxRMSDBFS,
                  effectsActive: s.hasPreInsert || s.hasPostInsert, effectsLatencyFrames: s.latency?.insertFrames ?? 0)
        outputFastRMSDBFS = s.outputLevel?.maxFastRMSDBFS
        outputTruePeakDBTP = s.outputLevel?.maxTruePeakDBTP
        phaseLatencyFrames = s.latency?.phaseFrames ?? 0
        phaseCorrectionNote = s.phaseCorrectionSkipped
        outputLoudness = s.outputLoudness
        pairs = s.pairs.compactMap { p in
            ChannelPair(channels: p.channels).map {
                EnginePairStatus(pair: $0, enabled: p.enabled, profileID: p.profileID, bypassed: p.bypassed,
                                 peakDBFS: s.phase == .running ? p.peakDBFS : nil)
            }
        }
        levelMatchedBypass = s.bypassMode == .levelMatched
        bypassGainDB = s.bypassGainDB
        tapKind = s.tapKind
        tapGainUnknown = s.tapGainUnknown
        tapFallbackReason = s.tapFallbackReason
    }
}

/// Safe mode: the engine is inert and refuses to start.
public final class InertEngine: EngineControlling, @unchecked Sendable {
    private let lock = NSLock()
    private var _bypass = false
    public init() {}
    public func start() throws { throw EngineFailure.safeMode }
    public func stop() {}
    public var bypass: Bool {
        get { lock.withLock { _bypass } }
        set { lock.withLock { _bypass = newValue } }
    }
    public func attach(resolver: ProfileResolver) {}
    public func audition(_ eq: StereoEQ?, profileID: UUID?) throws {}
    public func endAudition() {}
    public var status: EngineStatus { .stopped }
    public func statusUpdates() -> AsyncStream<EngineStatus> {
        AsyncStream { $0.yield(.stopped) }
    }
    /// A synthetic (marked) spectrum so spectrum views have something to lay out; they show the engine as stopped.
    public func outputSpectrum(bandsPerOctave: Int) -> SpectrumSnapshot? {
        .synthetic(bandsPerOctave: bandsPerOctave, time: Date().timeIntervalSinceReferenceDate)
    }
}

// MARK: - Devices

/// `AudioDevice` enumeration + `AudioDeviceMonitor` events (read-only; never changes anything).
public final class LiveDeviceProvider: AudioDeviceProviding, @unchecked Sendable {
    private let monitor = AudioDeviceMonitor()
    public init() {}

    public func devices() -> [DeviceSummary] {
        ((try? AudioDevice.all()) ?? []).filter { !$0.isHidden }.map(DeviceSummary.init)
    }

    public func defaultOutput() -> DeviceSummary? { AudioDevice.defaultOutput().map(DeviceSummary.init) }

    public func changes() -> AsyncStream<Void> {
        let m = monitor
        return AsyncStream(bufferingPolicy: .bufferingNewest(1)) { cont in
            let t = m.addHandler { _ in cont.yield(()) }
            cont.onTermination = { _ in m.removeHandler(t) }
        }
    }
}

extension DeviceSummary {
    init(_ d: AudioDevice) {
        self.init(uid: d.uid, name: d.name, transport: d.transportType.rawValue, isVirtual: d.isVirtual,
                  inputChannels: d.inputChannels, outputChannels: d.outputChannels, sampleRate: d.nominalSampleRate,
                  outputDataSource: d.outputDataSourceName, inputDataSource: d.inputDataSourceName,
                  isDefaultOutput: d.isDefaultOutput, isDefaultInput: d.isDefaultInput,
                  defaultPair: d.outputChannels >= 2 ? (ChannelPair(channels: d.preferredStereoChannels) ?? .front) : .front)
    }
}

// MARK: - Measurement I/O

/// `PlayRecordSession` behind the app's audio seam. Adds its own hard ceiling check on top of the
/// session's: anything louder than `AudioSafety.hardMaxDBFS` is refused before Core Audio is touched.
public struct LiveAudioRunner: MeasurementAudioRunning {
    public init() {}

    public func playRecord(_ r: PlayRecordRequest, signal: [Float]) async throws -> RecordedTake {
        guard r.maxOutputGainDB.isFinite, r.maxOutputGainDB <= AudioSafety.hardMaxDBFS else {
            throw WizardRefusal.levelAboveHardMaximum
        }
        let cfg = PlayRecordSession.Configuration(
            outputDeviceUID: r.outputUID, outputChannels: r.outputChannels,
            inputDeviceUID: r.inputUID, inputChannels: r.inputChannels,
            sampleRate: r.sampleRate, maxOutputGainDB: r.maxOutputGainDB, tailSeconds: r.tailSeconds,
            allowPhysicalOutput: r.allowPhysicalOutput)
        return RecordedTake(try await PlayRecordSession(cfg).runAsync(signal: [signal]))
    }
}

extension RecordedTake {
    /// From RTAudio's result (T20 made `PlayRecordResult` publicly constructible, so fakes can build either).
    public init(_ r: PlayRecordResult) {
        self.init(recording: r.recording, sampleRate: r.sampleRate, appliedGainDB: r.appliedGainDB,
                  overloadCount: r.overloadCount, discontinuityCount: r.discontinuityCount)
    }
}

/// Safe mode: refuses every play+record.
public struct RefusingAudioRunner: MeasurementAudioRunning {
    public init() {}
    public func playRecord(_ request: PlayRecordRequest, signal: [Float]) async throws -> RecordedTake {
        throw WizardRefusal.safeMode
    }
}

// MARK: - Permissions

public struct LivePermissions: PermissionProviding {
    public init() {}
    public func microphone() -> PermissionState { PermissionState(AudioPermissions.microphone()) }
    public func systemAudioRecording() -> PermissionState { PermissionState(AudioPermissions.systemAudioCapture()) }
    public func requestMicrophone() async -> Bool {
        if AVCaptureDevice.authorizationStatus(for: .audio) == .authorized { return true }
        return await AVCaptureDevice.requestAccess(for: .audio)
    }
}

/// Safe mode: reports state, never prompts.
public struct NonPromptingPermissions: PermissionProviding {
    public init() {}
    public func microphone() -> PermissionState { PermissionState(AudioPermissions.microphone()) }
    public func systemAudioRecording() -> PermissionState { .unknown }
    public func requestMicrophone() async -> Bool { false }
}

extension PermissionState {
    init(_ s: AudioPermissions.Status) {
        switch s {
        case .authorized: self = .granted
        case .denied, .restricted: self = .denied
        case .notDetermined: self = .notDetermined
        case .unknown: self = .unknown
        }
    }
}

// MARK: - Files, login item, URLs

public struct SystemTrash: FileTrashing {
    public init() {}
    public func trash(_ url: URL) throws {
        try FileManager.default.trashItem(at: url, resultingItemURL: nil)
    }
}

/// `SMAppService.mainApp`, but only registers when explicitly allowed (`RT_ENABLE_LOGIN_ITEM=1`)
/// *and* the app runs from /Applications — development and ad-hoc builds only store the preference.
public struct LoginItemController: LoginItemControlling {
    public let allowRegistration: Bool
    public init(allowRegistration: Bool) { self.allowRegistration = allowRegistration }

    public func setEnabled(_ on: Bool) throws -> LoginItemOutcome {
        guard allowRegistration, Bundle.main.bundlePath.hasPrefix("/Applications/") else {
            return .deferred(reason: "Saved. Launch at login takes effect in an installed build (development builds never register a login item).")
        }
        let service = SMAppService.mainApp
        if on { try service.register() } else { try service.unregister() }
        switch service.status {
        case .enabled: return .registered
        case .requiresApproval: return .requiresApproval
        default: return .unregistered
        }
    }
}

public struct WorkspaceURLOpener: URLOpening {
    public init() {}
    public func open(_ url: URL) {
        DispatchQueue.main.async { NSWorkspace.shared.open(url) }
    }
}
