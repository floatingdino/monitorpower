import Foundation
import RTEngine
import RTHost
import RTProfile

// The seams between the app's view models and the system. Live implementations: LiveServices.swift.
// Tests inject fakes. Nothing in a view model talks to Core Audio, TCC or the file system's Trash
// except through these.

// MARK: - Devices

/// One output as the profile rules see it (device + selected data source).
public struct OutputIdentity: Equatable, Hashable, Sendable {
    public var uid: String
    public var name: String
    /// Selected output data source, e.g. "Headphones" vs "MacBook Pro Speakers".
    public var dataSource: String?
    public var isVirtual: Bool

    public init(uid: String, name: String, dataSource: String? = nil, isVirtual: Bool = false) {
        self.uid = uid; self.name = name; self.dataSource = dataSource; self.isVirtual = isVirtual
    }

    /// Key for `ProfileResolver`.
    public var resolverOutput: ProfileResolver.Output { .init(uid: uid, name: name, dataSource: dataSource) }

    /// "Device — Data source".
    public var displayName: String { dataSource.map { "\(name) — \($0)" } ?? name }

    /// Assignment rule for this output; `dataSourceOnly` scopes it to the current data source.
    public func match(dataSourceOnly: Bool) -> DeviceMatch {
        DeviceMatch(deviceUID: uid, deviceName: name, dataSource: dataSourceOnly ? dataSource : nil)
    }
}

/// A device snapshot as the UI needs it.
public struct DeviceSummary: Identifiable, Equatable, Hashable, Sendable {
    public var id: String { uid }
    public var uid: String
    public var name: String
    /// Transport name ("usb", "builtIn", "virtual", …).
    public var transport: String
    public var isVirtual: Bool
    public var inputChannels: Int
    public var outputChannels: Int
    public var sampleRate: Double
    public var outputDataSource: String?
    public var inputDataSource: String?
    public var isDefaultOutput: Bool
    public var isDefaultInput: Bool
    /// The device's default (preferred) stereo output pair; the engine's main pair (T25).
    public var defaultPair: ChannelPair

    public init(uid: String, name: String, transport: String = "usb", isVirtual: Bool = false,
                inputChannels: Int = 0, outputChannels: Int = 0, sampleRate: Double = 48_000,
                outputDataSource: String? = nil, inputDataSource: String? = nil,
                isDefaultOutput: Bool = false, isDefaultInput: Bool = false, defaultPair: ChannelPair = .front) {
        self.defaultPair = defaultPair
        self.uid = uid; self.name = name; self.transport = transport; self.isVirtual = isVirtual
        self.inputChannels = inputChannels; self.outputChannels = outputChannels; self.sampleRate = sampleRate
        self.outputDataSource = outputDataSource; self.inputDataSource = inputDataSource
        self.isDefaultOutput = isDefaultOutput; self.isDefaultInput = isDefaultInput
    }

    public var outputIdentity: OutputIdentity {
        OutputIdentity(uid: uid, name: name, dataSource: outputDataSource, isVirtual: isVirtual)
    }

    /// More than one stereo pair: the Devices tab lists its pairs (T25).
    public var hasMultiplePairs: Bool { outputChannels > 2 }

    /// The device's stereo pairs: the default pair first, then the other aligned pairs not overlapping it.
    public var stereoPairs: [ChannelPair] {
        let others = ChannelPair.pairs(outputChannels: outputChannels).filter {
            ![$0.left, $0.right].contains(defaultPair.left) && ![$0.left, $0.right].contains(defaultPair.right)
        }
        return (defaultPair.fits(outputChannels: outputChannels) ? [defaultPair] : []) + others
    }

    /// Resolver key with the pair information (default pair + channel count).
    public var resolverOutput: ProfileResolver.Output {
        .init(uid: uid, name: name, dataSource: outputDataSource, defaultPair: defaultPair, outputChannels: outputChannels)
    }
}

/// One additional stereo pair as the engine reports it (T25).
public struct EnginePairStatus: Equatable, Sendable {
    public var pair: ChannelPair
    public var enabled: Bool
    public var profileID: UUID?
    public var bypassed: Bool
    public var peakDBFS: Double?

    public init(pair: ChannelPair, enabled: Bool, profileID: UUID? = nil, bypassed: Bool = false, peakDBFS: Double? = nil) {
        self.pair = pair; self.enabled = enabled; self.profileID = profileID; self.bypassed = bypassed; self.peakDBFS = peakDBFS
    }
}

/// Device enumeration and change notifications.
public protocol AudioDeviceProviding: AnyObject, Sendable {
    func devices() -> [DeviceSummary]
    func defaultOutput() -> DeviceSummary?
    /// Fires whenever devices, defaults, data sources or rates change.
    func changes() -> AsyncStream<Void>
}

// MARK: - Engine

/// Why the engine is not running, in app terms (mapped from `CorrectionEngineError`).
public enum EngineFailure: Error, Equatable, Sendable {
    /// System Audio Recording is not allowed (the tap never delivered audio).
    case permissionMissing(status: String)
    /// The tap started but never ran, although permission reads as granted.
    case noAudioCycles
    case noOutputDevice
    case outputNotFound(uid: String)
    case unsupportedOutput(name: String, reason: String)
    case outputHogged(name: String)
    /// Safe mode (`RT_APP_SAFE_MODE=1`) refuses to start the engine.
    case safeMode
    case other(String)
}

public enum EnginePhase: Equatable, Sendable {
    case stopped, starting, running, waitingForDevice
    case failed(EngineFailure)
}

/// Engine state for the UI (a projection of `CorrectionEngine.Status`).
public struct EngineStatus: Equatable, Sendable {
    public var phase: EnginePhase
    public var output: OutputIdentity?
    public var sampleRate: Double
    public var activeProfileID: UUID?
    public var bypassed: Bool
    public var cycles: Int
    /// Smoothed DSP time / buffer period.
    public var callbackLoad: Double
    /// Frames the safety limiter reduced since start.
    public var limitedFrames: Int
    public var bufferFrames: Int?
    /// Latency the slot-in path adds, frames at `sampleRate`.
    public var addedLatencyFrames: Int?
    public var restarts: Int
    public var lastRebuildReason: String?
    /// Output meter after EQ + effects (loudest channel), dBFS; nil when not running.
    public var outputPeakDBFS: Double?
    public var outputRMSDBFS: Double?
    /// RMS over ~50 ms (T72, for the menu-bar VU needle, which applies its own ballistics); nil = use `outputRMSDBFS`.
    public var outputFastRMSDBFS: Double?
    /// T76: true peak (BS.1770-4 Annex 2, loudest channel, 300 ms decay), dBTP; nil = not measured (use
    /// `outputPeakDBFS`). Drives the menu-bar needle.
    public var outputTruePeakDBTP: Double?
    /// T75: loudness of the corrected output (momentary / short-term / integrated LUFS, BS.1770-4); nil when not
    /// running or not measured. LUFS-I integrates since the last reset (silence ≥ 3 s then audio, output / profile /
    /// bypass change, or `EngineControlling.resetOutputLoudness()`).
    public var outputLoudness: OutputLoudness?
    /// Effects (Audio Unit chains) currently in the output path.
    public var effectsActive: Bool
    /// Latency of the effects, frames (part of `addedLatencyFrames`).
    public var effectsLatencyFrames: Int
    /// T83: latency of the active profile's phase correction, frames (part of `addedLatencyFrames`); 0 = none.
    public var phaseLatencyFrames = 0
    /// T83: why the active profile's phase correction is not playing (e.g. above 96 kHz); nil otherwise.
    public var phaseCorrectionNote: String?
    /// Additional stereo pairs with a setting (T25).
    public var pairs: [EnginePairStatus] = []
    /// Bypass is level-matched (T31) and the gain it applies to the main output (dB, ≤ 0; 0 when bit-transparent).
    public var levelMatchedBypass = true
    public var bypassGainDB: Double = 0
    /// The process tap running (T49): `.outputDeviceStream` normally; `.global` after a fallback. nil when stopped.
    public var tapKind: CorrectionEngine.TapKind?
    /// The running tap is a mixdown of unknown gain, so corrected audio may be quieter than uncorrected (T49).
    public var tapGainUnknown = false
    /// Why the device-stream tap fell back to the global mixdown, if it did.
    public var tapFallbackReason: String?

    public init(phase: EnginePhase = .stopped, output: OutputIdentity? = nil, sampleRate: Double = 0,
                activeProfileID: UUID? = nil, bypassed: Bool = false, cycles: Int = 0, callbackLoad: Double = 0,
                limitedFrames: Int = 0, bufferFrames: Int? = nil, addedLatencyFrames: Int? = nil,
                restarts: Int = 0, lastRebuildReason: String? = nil, outputPeakDBFS: Double? = nil,
                outputRMSDBFS: Double? = nil, effectsActive: Bool = false, effectsLatencyFrames: Int = 0) {
        self.phase = phase; self.output = output; self.sampleRate = sampleRate
        self.activeProfileID = activeProfileID; self.bypassed = bypassed; self.cycles = cycles
        self.callbackLoad = callbackLoad; self.limitedFrames = limitedFrames; self.bufferFrames = bufferFrames
        self.addedLatencyFrames = addedLatencyFrames; self.restarts = restarts; self.lastRebuildReason = lastRebuildReason
        self.outputPeakDBFS = outputPeakDBFS; self.outputRMSDBFS = outputRMSDBFS
        self.effectsActive = effectsActive; self.effectsLatencyFrames = effectsLatencyFrames
    }

    public static let stopped = EngineStatus()

    /// This status with the values that move on every cycle (counters, load, meters) taken from `other`.
    func keepingLiveValues(of other: EngineStatus) -> EngineStatus {
        var s = self
        s.cycles = other.cycles; s.callbackLoad = other.callbackLoad; s.limitedFrames = other.limitedFrames
        s.outputPeakDBFS = other.outputPeakDBFS; s.outputRMSDBFS = other.outputRMSDBFS
        s.outputFastRMSDBFS = other.outputFastRMSDBFS; s.outputTruePeakDBTP = other.outputTruePeakDBTP
        s.outputLoudness = other.outputLoudness
        for i in s.pairs.indices { s.pairs[i].peakDBFS = i < other.pairs.count ? other.pairs[i].peakDBFS : nil }
        return s
    }

    public var isRunning: Bool { phase == .running }
    /// Wanted on (running, starting, or waiting for a device).
    public var isActive: Bool {
        switch phase {
        case .running, .starting, .waitingForDevice: return true
        default: return false
        }
    }
    public var addedLatencyMilliseconds: Double? {
        guard let f = addedLatencyFrames, sampleRate > 0 else { return nil }
        return Double(f) / sampleRate * 1000
    }
}

/// The correction engine as the app uses it. Live: `LiveCorrectionEngine` (CorrectionEngine in
/// follow-default mode, muted-when-tapped device-stream tap with global fallback, attached `ProfileResolver`).
///
/// Contract mirrored by fakes: once a resolver is attached, the engine consults it before audio
/// starts on every new output (device or data source change) and again whenever the resolver's
/// store reports a change.
public protocol EngineControlling: AnyObject, Sendable {
    /// Start; blocks up to the first-cycle watchdog. Call off the main thread. Throws `EngineFailure`.
    func start() throws
    /// Stop and tear down; restores normal (uncorrected) playback. Idempotent.
    func stop()
    /// User bypass (A/B), ramped.
    var bypass: Bool { get set }
    /// Make `resolver` the engine's profile provider (T13 auto-switching).
    func attach(resolver: ProfileResolver)
    /// Temporarily play `eq` (manual PEQ audition) until ``endAudition()``.
    func audition(_ eq: StereoEQ?, profileID: UUID?) throws
    /// Audition with the profile's per-channel alignment (T43). Default: `audition(_:profileID:)` (alignment ignored).
    func audition(_ eq: StereoEQ?, alignment: ChannelAlignment, profileID: UUID?) throws
    /// Audition that keeps the profile's phase correction (T83), so auditioning an edit does not drop it and jump the
    /// latency. Default: `audition(_:alignment:profileID:)` (phase ignored).
    func audition(_ eq: StereoEQ?, alignment: ChannelAlignment, phase: PhaseCorrection?, profileID: UUID?) throws
    /// Go back to the resolver's profile for the current output.
    func endAudition()
    var status: EngineStatus { get }
    func statusUpdates() -> AsyncStream<EngineStatus>
    /// Runs `effects`' pre-/post-EQ plug-in chains in the output path (nil = none). Default: ignored.
    func installEffects(_ effects: OutputEffects?)
    /// Level-matched (true, default) or bit-transparent bypass (T31), for the main output and every pair. Default: ignored.
    func setLevelMatchedBypass(_ on: Bool)
    /// T56: spectrum of what the main output is playing (corrected, after effects), in 1/`bandsPerOctave`-octave
    /// bands; nil while not running. Polling keeps the engine's lock-free capture armed for about a second, so call it
    /// at UI rate only while a spectrum is on screen. Default: nil.
    func outputSpectrum(bandsPerOctave: Int) -> SpectrumSnapshot?
    /// T75: restart the output's integrated loudness (LUFS-I) now (the monitor's readout click). Default: ignored.
    func resetOutputLoudness()
}

extension EngineControlling {
    public func audition(_ eq: StereoEQ?, alignment: ChannelAlignment, profileID: UUID?) throws {
        try audition(eq, profileID: profileID)
    }
    public func audition(_ eq: StereoEQ?, alignment: ChannelAlignment, phase: PhaseCorrection?, profileID: UUID?) throws {
        try audition(eq, alignment: alignment, profileID: profileID)
    }
    public func installEffects(_ effects: OutputEffects?) {}
    public func setLevelMatchedBypass(_ on: Bool) {}
    public func outputSpectrum(bandsPerOctave: Int) -> SpectrumSnapshot? { nil }
    public func resetOutputLoudness() {}
}

// MARK: - Measurement I/O

/// One play+record run (see `PlayRecordSession.Configuration`).
public struct PlayRecordRequest: Equatable, Sendable {
    public var outputUID: String
    public var outputChannels: [Int]
    public var inputUID: String
    public var inputChannels: [Int]
    public var sampleRate: Double
    /// Peak ceiling in dBFS; the signal is scaled down if it exceeds it. Never above −6.
    public var maxOutputGainDB: Double
    /// Must be true to play on a non-virtual device; only set after the user confirmed.
    public var allowPhysicalOutput: Bool
    public var tailSeconds: Double

    public init(outputUID: String, outputChannels: [Int], inputUID: String, inputChannels: [Int],
                sampleRate: Double, maxOutputGainDB: Double, allowPhysicalOutput: Bool, tailSeconds: Double = 0.5) {
        self.outputUID = outputUID; self.outputChannels = outputChannels; self.inputUID = inputUID
        self.inputChannels = inputChannels; self.sampleRate = sampleRate; self.maxOutputGainDB = maxOutputGainDB
        self.allowPhysicalOutput = allowPhysicalOutput; self.tailSeconds = tailSeconds
    }
}

/// What a play+record run returns (the app's sendable view of RTAudio's `PlayRecordResult`, see
/// `RecordedTake.init(_:)`).
public struct RecordedTake: Sendable {
    /// One row per requested input channel; index 0 aligned with signal start.
    public var recording: [[Float]]
    public var sampleRate: Double
    /// Gain applied by the output ceiling guard (≤ 0 dB).
    public var appliedGainDB: Double
    public var overloadCount: Int
    public var discontinuityCount: Int

    public init(recording: [[Float]], sampleRate: Double, appliedGainDB: Double = 0,
                overloadCount: Int = 0, discontinuityCount: Int = 0) {
        self.recording = recording; self.sampleRate = sampleRate; self.appliedGainDB = appliedGainDB
        self.overloadCount = overloadCount; self.discontinuityCount = discontinuityCount
    }

    public var isClean: Bool { overloadCount == 0 && discontinuityCount == 0 }
}

/// Plays a buffer and records. Live: `PlayRecordSession` (physical-output and gain-ceiling guards).
public protocol MeasurementAudioRunning: Sendable {
    func playRecord(_ request: PlayRecordRequest, signal: [Float]) async throws -> RecordedTake
}

// MARK: - Permissions, files, system

public enum PermissionState: String, Sendable, Equatable {
    case granted, denied, notDetermined, unknown
}

public protocol PermissionProviding: Sendable {
    /// Microphone (needed to record any input device, also virtual ones).
    func microphone() -> PermissionState
    /// System Audio Recording, read-only and diagnostic only (private preflight; may be `.unknown`).
    func systemAudioRecording() -> PermissionState
    /// Shows the microphone prompt if not determined. Returns whether access is granted.
    func requestMicrophone() async -> Bool
}

/// Moves files to the Trash (recoverable) instead of deleting them.
public protocol FileTrashing: Sendable {
    func trash(_ url: URL) throws
}

public enum LoginItemOutcome: Equatable, Sendable {
    case registered
    case unregistered
    /// Needs approval in System Settings → General → Login Items.
    case requiresApproval
    /// Preference stored but not registered (development builds; see `AppLaunchFlags`).
    case deferred(reason: String)
}

public protocol LoginItemControlling: Sendable {
    func setEnabled(_ on: Bool) throws -> LoginItemOutcome
}

public protocol URLOpening: Sendable {
    func open(_ url: URL)
}
