import CoreAudio
import Foundation
import RTAudio
import RTCore
import RTProfile

/// Errors from ``CorrectionEngine``. Each case says exactly what failed and what the user/caller can do.
public enum CorrectionEngineError: Error, Equatable, Sendable, CustomStringConvertible {
    /// The tap's IOProc never ran within the first-cycle watchdog and the System Audio Recording permission is
    /// not granted to the responsible app (`status` from the read-only TCC preflight: notDetermined/denied/unknown).
    case systemAudioPermissionMissing(status: String, waitedSeconds: Double)
    /// The IOProc never ran although the permission reads as granted (device stalled or HAL problem).
    case noAudioCycles(waitedSeconds: Double)
    /// Follow-default mode, but there is no default output device.
    case noOutputDevice
    /// The selected output device is not present.
    case outputDeviceNotFound(uid: String)
    /// Rendering to a non-virtual device (or muting system audio) needs `Configuration.allowPhysicalOutput`.
    case physicalOutputNotAllowed(uid: String, name: String)
    /// The device can't be the tap aggregate's output (nested aggregate / multi-output device, no outputs…).
    case unsupportedOutputDevice(uid: String, reason: String)
    /// Another process holds the device in hog (exclusive) mode; nothing else can play to it.
    case outputDeviceHogged(uid: String, ownerPID: Int32)
    /// A Core Audio call failed.
    case coreAudio(String)
    /// Invalid engine configuration.
    case invalidConfiguration(String)

    public var description: String {
        switch self {
        case let .systemAudioPermissionMissing(s, w):
            return "No audio from the process tap after \(w) s: System Audio Recording permission is \(s) for the "
                + "responsible app. Allow it in System Settings → Privacy & Security → Screen & System Audio Recording."
        case let .noAudioCycles(w): return "Tap aggregate started but its IOProc never ran within \(w) s (permission reads granted)"
        case .noOutputDevice: return "There is no default output device"
        case let .outputDeviceNotFound(uid): return "Output device \(uid) is not connected"
        case let .physicalOutputNotAllowed(uid, name):
            return "Refusing to render to physical device \(name) [\(uid)] (or mute system audio) without allowPhysicalOutput"
        case let .unsupportedOutputDevice(uid, r): return "Output device \(uid) is not supported: \(r)"
        case let .outputDeviceHogged(uid, pid): return "Output device \(uid) is in exclusive (hog) mode, owned by pid \(pid)"
        case let .coreAudio(s): return "Core Audio error: \(s)"
        case let .invalidConfiguration(s): return "Invalid engine configuration: \(s)"
        }
    }
}

/// The live "slot-in" correction engine.
///
/// A process tap captures what other apps play, a process-private aggregate device wraps the tap with the real
/// output device as clock main, and one IOProc runs tap → ``EQRenderer`` → output device channels. With a muting
/// source (the app uses `.outputDeviceStream(mute: .mutedWhenTapped)`, T49) and `.followDefault` the user keeps using the normal
/// default output while every app's output is corrected; the dry originals are silenced only while our IOProc
/// runs, so a crash or stop falls back to uncorrected audio rather than silence.
///
/// Threading: all reconfiguration runs on a private serial queue. Public methods are thread-safe. The IOProc
/// only touches preallocated memory (see ``EQRenderer``). Status is published through ``statusUpdates()`` /
/// ``addStatusHandler(_:)`` (handlers run on a private notification queue) and readable via ``status``.
///
/// Safety: by default the engine refuses to render to non-virtual devices and refuses muting sources; set
/// ``Configuration/allowPhysicalOutput`` for the real product path.
public final class CorrectionEngine: @unchecked Sendable {

    // MARK: Configuration

    /// Where the corrected audio goes.
    public enum OutputSelection: Sendable, Equatable {
        /// Follow the system default output device (rebuild on every change).
        case followDefault
        /// A fixed device; the engine waits while it is absent and resumes when it reappears.
        case device(uid: String)
    }

    /// What gets captured.
    public enum TapSource: Sendable, Equatable {
        /// Stereo mixdown of every process except this one (RTAudio `SystemAudioTap`). Its gain is **not** unity and
        /// depends on the device (measured −6.2 dB on a 4-channel Scarlett, about −20.7 dB on a 32-channel virtual
        /// device; docs/process-tap.md, T49). Kept as the fallback of ``outputDeviceStream(mute:excludedPIDs:)``.
        case global(mute: SystemAudioTap.MuteBehavior, excludedPIDs: [pid_t] = [])
        /// Experimental: stereo mixdown of every process except this one, restricted to what is sent to the
        /// output device (apps pinned to other devices are left alone). Same unknown gain as `.global`.
        case outputDeviceOnly(mute: SystemAudioTap.MuteBehavior)
        /// Product path (T49): every process except this one on the output device's stream that carries the main
        /// output channels (`CATapDescription(excludingProcesses:deviceUID:stream:)`). Unity gain; the tap has the
        /// stream's own channel layout, tap channel k = device channel (stream's first channel + k). Channels the
        /// engine does not render are passed through unchanged. Falls back to `.global` (reported in
        /// ``Status/tapKind`` / ``Status/tapFallbackReason``) when the stream tap can't be built or started.
        case outputDeviceStream(mute: SystemAudioTap.MuteBehavior, excludedPIDs: [pid_t] = [])
        /// Unmuted tap of the given processes' output on one device stream (or, with `deviceUID == nil`, a
        /// stereo mixdown of everything they play). For tests and diagnostics; never mutes anything.
        case processes(pids: [pid_t], deviceUID: String?, stream: Int = 0)

        var mutes: Bool {
            switch self {
            case let .global(m, _), let .outputDeviceOnly(m), let .outputDeviceStream(m, _): return m != .unmuted
            case .processes: return false
            }
        }

        /// The kind of tap this source builds when nothing falls back.
        public var kind: TapKind {
            switch self {
            case .global: return .global
            case .outputDeviceOnly: return .outputDeviceOnly
            case .outputDeviceStream: return .outputDeviceStream
            case let .processes(_, uid, _): return uid == nil ? .processesMixdown : .processesStream
            }
        }
    }

    /// The kind of process tap running (T49).
    public enum TapKind: String, Sendable, Equatable, Codable {
        /// Global stereo mixdown (unknown, device-dependent gain).
        case global
        /// Stereo mixdown restricted to the output device (unknown gain).
        case outputDeviceOnly
        /// The output device's stream, every process but ours (unity gain, stream channel layout).
        case outputDeviceStream
        /// Stereo mixdown of an include-list of processes (unknown gain).
        case processesMixdown
        /// An include-list of processes on one device stream (unity gain).
        case processesStream

        /// The tap delivers the apps' samples at unity gain (a device-stream tap). Mixdown taps scale by an amount
        /// that depends on the device's channel count, which we do not know and do not compensate.
        public var isUnityGain: Bool { self == .outputDeviceStream || self == .processesStream }
    }

    /// What a ``TapSource/outputDeviceStream(mute:excludedPIDs:)`` source does on a device (pure; T49).
    public enum StreamTapPlan: Sendable, Equatable {
        /// Tap this output stream.
        case stream(AudioDeviceStreamChannels)
        /// Use the global mixdown instead, for this reason.
        case fallback(reason: String)
    }

    /// Which output stream to tap for the main output channels `mainChannels` on a device with `streams` (output
    /// streams in device order), or why the global fallback is needed: no readable streams, main channels on no
    /// stream or spread over several, or more channels in the stream than the IO path preallocates.
    public static func streamTapPlan(mainChannels: [Int], streams: [AudioDeviceStreamChannels]) -> StreamTapPlan {
        guard !streams.isEmpty else { return .fallback(reason: "the device's output streams could not be read") }
        guard let s = AudioDevice.stream(containingAll: mainChannels, in: streams) else {
            let names = mainChannels.map { String($0 + 1) }.joined(separator: "–")
            return .fallback(reason: "main outputs \(names) are not all on one output stream")
        }
        guard s.channelCount <= RenderState.maxInputs else {
            return .fallback(reason: "output stream \(s.index) has \(s.channelCount) channels (at most \(RenderState.maxInputs) supported)")
        }
        return .stream(s)
    }

    /// Engine options.
    public struct Configuration: Sendable {
        public var output: OutputSelection
        public var source: TapSource
        /// 0-based output-device channels to render to; nil = the device's preferred stereo pair
        /// (`kAudioDevicePropertyPreferredChannelsForStereo`), or channel 0 on mono devices.
        public var outputChannels: [Int]?
        /// Must be true to render to anything but a `.virtual` device and to use a muting source.
        public var allowPhysicalOutput: Bool
        /// First-cycle watchdog: how long to wait for the first IOProc call before failing (permission check).
        public var firstCycleTimeout: TimeInterval
        /// How long to wait for the new aggregate to publish its streams.
        public var aggregateTimeout: TimeInterval
        /// Debounce for rebuilds triggered by device events.
        public var restartDelay: TimeInterval
        /// Stall watchdog / status refresh period while running (0 disables).
        public var watchdogInterval: TimeInterval
        /// IO buffer size requested for the engine's aggregate (`kAudioDevicePropertyBufferFrameSize`, a per-client
        /// HAL property, clamped to the allowed range). nil = HAL default (typically 512). Smaller = less added
        /// latency, more CPU wake-ups. Applied right after the aggregate starts.
        public var ioBufferFrames: Int?
        /// DSP options.
        public var renderer: EQRenderer.Configuration
        /// Most additional stereo pairs (T25) rendered besides the primary `outputChannels` pair. Each gets its own
        /// preallocated 2-channel ``EQRenderer``; lanes exist for the pairs named in ``PairSetting``s first, then the
        /// device's other aligned pairs (2–3, 4–5, …), so enabling a listed pair never needs a stream restart.
        public var maxAdditionalPairs: Int

        public init(output: OutputSelection = .followDefault,
                    source: TapSource = .global(mute: .mutedWhenTapped),
                    outputChannels: [Int]? = nil, allowPhysicalOutput: Bool = false,
                    firstCycleTimeout: TimeInterval = 2, aggregateTimeout: TimeInterval = 2,
                    restartDelay: TimeInterval = 0.3, watchdogInterval: TimeInterval = 1,
                    ioBufferFrames: Int? = nil,
                    renderer: EQRenderer.Configuration = EQRenderer.Configuration(),
                    maxAdditionalPairs: Int = 8) {
            self.maxAdditionalPairs = max(0, maxAdditionalPairs)
            self.ioBufferFrames = ioBufferFrames
            self.output = output
            self.source = source
            self.outputChannels = outputChannels
            self.allowPhysicalOutput = allowPhysicalOutput
            self.firstCycleTimeout = firstCycleTimeout
            self.aggregateTimeout = aggregateTimeout
            self.restartDelay = restartDelay
            self.watchdogInterval = watchdogInterval
            self.renderer = renderer
        }
    }

    // MARK: Status

    /// Lifecycle phase.
    public enum Phase: Sendable, Equatable {
        case stopped
        case starting
        case running
        /// Wanted running, but the output device is absent (unplugged / no default). Resumes automatically.
        case waitingForDevice
        /// Last (re)start failed; a later device event retries.
        case failed(CorrectionEngineError)
    }

    /// The output the engine renders to.
    public struct OutputInfo: Sendable, Equatable {
        public var uid: String
        public var name: String
        /// Selected output data source (e.g. "Headphones"), when the device has one.
        public var dataSource: String?
        public var transport: AudioTransportType
        public var isVirtual: Bool
        /// 0-based device channels written by the primary pair.
        public var channels: [Int]
        /// Total output channels of the device (for validating additional pairs, T25).
        public var deviceOutputChannels: Int

        public init(uid: String, name: String, dataSource: String? = nil, transport: AudioTransportType = .unknown,
                    isVirtual: Bool = false, channels: [Int] = [0, 1], deviceOutputChannels: Int? = nil) {
            self.uid = uid; self.name = name; self.dataSource = dataSource; self.transport = transport
            self.isVirtual = isVirtual; self.channels = channels
            self.deviceOutputChannels = deviceOutputChannels ?? ((channels.max() ?? -1) + 1)
        }
    }

    /// What an additional pair renders (T49).
    public enum PairInput: String, Sendable, Equatable, Codable {
        /// The audio apps sent to this pair's own channels (needs a device-stream tap whose stream carries the pair;
        /// otherwise the pair falls back to ``mainMix`` and ``Status/pairProblems`` says so).
        case ownChannels
        /// The main output's input duplicated onto this pair (the T25 behaviour: "the corrected Mac audio also plays
        /// there"). What apps sent to the pair's own channels is replaced while the pair is on.
        case mainMix
    }

    /// What to render on one additional stereo pair of the output device (T25). Each enabled pair runs its own
    /// ``EQRenderer`` (preamp, limiter, crossfaded swaps) on ``input``: the pair's own tapped channels or the main
    /// output's input duplicated (T49).
    public struct PairSetting: Sendable {
        /// Two 0-based output channels (left, right).
        public var channels: [Int]
        /// Rendered at all. A disabled pair fades out over 20 ms; then its channels are passed through unchanged from
        /// a device-stream tap (what apps sent there), or left untouched with a mixdown tap.
        public var enabled: Bool
        /// Profile for this pair (nil = flat).
        public var profile: Profile?
        /// Ramped bypass of this pair's EQ (combined with the user bypass; level-matched per the engine's bypass mode).
        public var bypassed: Bool
        /// What the pair processes. Default ``PairInput/ownChannels``; ``ProfileResolver`` asks for
        /// ``PairInput/mainMix``, which is what the app's channel-pair UI promises.
        public var input: PairInput

        public init(channels: [Int], enabled: Bool = true, profile: Profile? = nil, bypassed: Bool = false,
                    input: PairInput = .ownChannels) {
            self.channels = channels; self.enabled = enabled; self.profile = profile; self.bypassed = bypassed
            self.input = input
        }
    }

    /// State of one additional pair (T25).
    public struct PairStatus: Sendable, Equatable {
        public var channels: [Int]
        public var enabled: Bool
        public var profileID: UUID?
        /// Effective bypass (pair or user bypass).
        public var bypassed: Bool
        /// Peak level written to the pair's channels (meter ballistics as ``OutputLevel``); floor when silent.
        public var peakDBFS: Double

        public init(channels: [Int], enabled: Bool, profileID: UUID? = nil, bypassed: Bool = false,
                    peakDBFS: Double = OutputLevel.floorDB) {
            self.channels = channels; self.enabled = enabled; self.profileID = profileID; self.bypassed = bypassed
            self.peakDBFS = peakDBFS
        }
    }

    /// Why an additional pair can't be rendered on a device with `deviceOutputChannels` outputs whose primary pair is
    /// `primary`, or nil when it can.
    public static func pairProblem(_ channels: [Int], deviceOutputChannels: Int, primary: [Int]) -> String? {
        guard let p = ChannelPair(channels: channels), p.isWellFormed else {
            return "pair \(channels) is not two distinct channels ≥ 0"
        }
        guard p.fits(outputChannels: deviceOutputChannels) else {
            return "pair \(p.displayName) is not on the device (\(deviceOutputChannels) outputs)"
        }
        if primary.contains(p.left) || primary.contains(p.right) {
            return "pair \(p.displayName) overlaps the main pair \(primary.map { String($0 + 1) }.joined(separator: "–"))"
        }
        return nil
    }

    /// Latency added by the engine, in frames at ``Status/sampleRate``.
    public struct LatencyEstimate: Sendable, Equatable {
        /// Measured in the IOProc: output presentation sample time − tap input sample time.
        public var ioDeltaFrames: Int
        /// The aggregate's IO buffer size.
        public var bufferFrames: Int
        /// EQ stage: the main renderer's largest per-channel alignment delay (T43); 0 without one (IIR, no look-ahead).
        public var rendererFrames: Int
        /// The part of ``rendererFrames`` the opt-in phase correction adds (T82); 0 when it is off or not applied.
        public var phaseFrames: Int
        /// Output device latency + safety offset + stream latency (paid by normal playback too; not added).
        public var outputDeviceFrames: Int
        /// Pre- + post-EQ inserts (``RenderInsert/latencyFrames`` of the inserts in use).
        public var insertFrames: Int
        /// Best estimate of what the slot-in path adds versus playing directly: io delta + renderer + inserts.
        public var addedFrames: Int { ioDeltaFrames + rendererFrames + insertFrames }

        public init(ioDeltaFrames: Int, bufferFrames: Int, rendererFrames: Int = 0, outputDeviceFrames: Int = 0,
                    insertFrames: Int = 0, phaseFrames: Int = 0) {
            self.ioDeltaFrames = ioDeltaFrames; self.bufferFrames = bufferFrames; self.rendererFrames = rendererFrames
            self.phaseFrames = phaseFrames
            self.outputDeviceFrames = outputDeviceFrames; self.insertFrames = insertFrames
        }
    }

    /// Output level after the EQ and post-inserts, per written device channel (lock-free meter ballistics:
    /// peak with a 300 ms decay, RMS averaged over ~300 ms). dBFS; silence reads ``OutputLevel/floorDB``.
    public struct OutputLevel: Sendable, Equatable {
        public static let floorDB = -120.0
        public var peakDBFS: [Double]
        public var rmsDBFS: [Double]
        /// RMS averaged over ~50 ms (T72): for displays that apply their own ballistics (the menu-bar VU needle), so
        /// they are not smoothed twice. Empty when not measured.
        public var fastRMSDBFS: [Double]
        /// T76: true peak (ITU-R BS.1770-4 Annex 2, 4× oversampled below 88.2 kHz) per channel, dBTP, with the same
        /// 300 ms decay as `peakDBFS`. Empty when not measured.
        public var truePeakDBTP: [Double] = []
        /// Loudest channel's true peak (nil when not measured).
        public var maxTruePeakDBTP: Double? { truePeakDBTP.max() }
        /// Loudest channel's peak.
        public var maxPeakDBFS: Double { peakDBFS.max() ?? Self.floorDB }
        /// Loudest channel's RMS.
        public var maxRMSDBFS: Double { rmsDBFS.max() ?? Self.floorDB }
        /// Loudest channel's fast RMS (the slow RMS when no fast reading exists).
        public var maxFastRMSDBFS: Double { fastRMSDBFS.max() ?? maxRMSDBFS }
        public init(peakDBFS: [Double], rmsDBFS: [Double], fastRMSDBFS: [Double] = []) {
            self.peakDBFS = peakDBFS; self.rmsDBFS = rmsDBFS; self.fastRMSDBFS = fastRMSDBFS
        }
    }

    /// Observable engine state.
    public struct Status: Sendable, Equatable {
        public var phase: Phase
        public var output: OutputInfo?
        /// Aggregate (= output device) nominal rate the EQ runs at.
        public var sampleRate: Double
        /// Tap stream rate (follows the tapped device; drift-compensated to `sampleRate`).
        public var tapSampleRate: Double
        public var tapChannels: Int
        public var activeProfileID: UUID?
        /// Effective bypass (user bypass or assignment bypass).
        public var bypassed: Bool
        /// IOProc cycles since the last (re)start.
        public var cycles: Int
        /// Smoothed DSP time / buffer period (0…1+).
        public var callbackLoad: Double
        /// Peak DSP time / buffer period since start.
        public var peakCallbackLoad: Double
        /// HAL processor-overload notifications on the aggregate.
        public var overloads: Int
        /// Cycles whose DSP time exceeded the buffer period.
        public var lateCycles: Int
        public var latency: LatencyEstimate?
        /// T82: why the active profile's phase correction is not being applied (rate above 96 kHz, filter too long,
        /// subwoofers); nil when the profile has none or it is applied.
        public var phaseCorrectionSkipped: String?
        /// Frames the safety limiter reduced (since start).
        public var limitedFrames: Int
        /// Successful (re)builds since ``CorrectionEngine/start()``.
        public var restarts: Int
        /// Why the last rebuild happened.
        public var lastRebuildReason: String?
        /// Output meter (nil while not running).
        public var outputLevel: OutputLevel?
        /// T75: loudness of the corrected output (BS.1770-4 / R 128; see `Loudness.swift` for the integration window);
        /// nil while not running.
        public var outputLoudness: OutputLoudness?
        /// Pre-/post-EQ inserts currently in the signal path.
        public var hasPreInsert: Bool
        public var hasPostInsert: Bool
        /// Why an insert was left out (its `prepare` threw), if one was.
        public var insertError: String?
        /// Additional stereo pairs with a setting (T25), sorted by channel.
        public var pairs: [PairStatus] = []
        /// Pair settings that were refused (beyond the channel count, overlapping, over the lane limit).
        public var pairProblems: [String] = []
        /// Bypass mode (T31) and the gain bypass applies to the primary output's first channel (dB, ≤ 0; 0 when
        /// bit-transparent or flat).
        public var bypassMode: EQRenderer.BypassMode = .levelMatched
        public var bypassGainDB: Double = 0
        /// The tap running since the last successful (re)start (T49); nil while not started.
        public var tapKind: TapKind?
        /// The running tap is a mixdown whose gain is unknown (device-dependent, e.g. −6.2 dB on a 4-channel
        /// interface): corrected audio may be quieter than uncorrected. False for device-stream taps.
        public var tapGainUnknown: Bool = false
        /// Why a configured device-stream tap fell back to the global mixdown (nil when it did not).
        public var tapFallbackReason: String?
        /// The output stream tapped (device-stream taps only): tap channel k = device channel `firstChannel + k`.
        public var tapStream: AudioDeviceStreamChannels?
        /// SB4: device channels the running stream writes as subwoofers (after the main channels); empty = none.
        public var subwooferChannels: [Int] = []
        /// SB4: why subwoofers of the active profile are not rendered (channel not on the device, overlapping the main
        /// pair or an enabled pair, repeated).
        public var subwooferProblems: [String] = []

        public init(phase: Phase = .stopped, output: OutputInfo? = nil, sampleRate: Double = 0, tapSampleRate: Double = 0,
                    tapChannels: Int = 0, activeProfileID: UUID? = nil, bypassed: Bool = false, cycles: Int = 0,
                    callbackLoad: Double = 0, peakCallbackLoad: Double = 0, overloads: Int = 0, lateCycles: Int = 0,
                    latency: LatencyEstimate? = nil, limitedFrames: Int = 0, restarts: Int = 0,
                    lastRebuildReason: String? = nil, outputLevel: OutputLevel? = nil, hasPreInsert: Bool = false,
                    hasPostInsert: Bool = false, insertError: String? = nil) {
            self.phase = phase; self.output = output; self.sampleRate = sampleRate; self.tapSampleRate = tapSampleRate
            self.tapChannels = tapChannels; self.activeProfileID = activeProfileID; self.bypassed = bypassed
            self.cycles = cycles; self.callbackLoad = callbackLoad; self.peakCallbackLoad = peakCallbackLoad
            self.overloads = overloads; self.lateCycles = lateCycles; self.latency = latency
            self.limitedFrames = limitedFrames; self.restarts = restarts; self.lastRebuildReason = lastRebuildReason
            self.outputLevel = outputLevel; self.hasPreInsert = hasPreInsert; self.hasPostInsert = hasPostInsert
            self.insertError = insertError
        }

        static let initial = Status()
    }

    /// Returns the profile (and assignment bypass) to use for an output. Called on the engine queue before
    /// I/O starts on a new output, and on ``refreshProfile()``.
    public typealias ProfileProvider = @Sendable (OutputInfo) -> (profile: Profile?, bypassed: Bool)

    /// Returns the additional pairs (T25) for an output. Called right after the ``ProfileProvider`` (same moments).
    public typealias PairProvider = @Sendable (OutputInfo) -> [PairSetting]

    // MARK: State

    public let configuration: Configuration
    /// The DSP core (exposed for inspection; prefer the engine's apply/bypass API).
    public let renderer: EQRenderer
    /// T56: analyses the output spectrum ring of the running stream for `outputSpectrum(bandsPerOctave:)`.
    private let spectrumAnalyzer = SpectrumAnalyzer()
    /// T75: integrates the running stream's loudness sub-blocks (drained on every `status` read).
    private let loudnessMeter = LoudnessMeter()

    private let queue = DispatchQueue(label: "RTEngine.CorrectionEngine")
    private let notifyQueue = DispatchQueue(label: "RTEngine.CorrectionEngine.notify")
    private let statusLock = NSLock()
    private var base = Status.initial
    private var handlers: [UUID: @Sendable (Status) -> Void] = [:]

    // queue-confined
    private var wantRunning = false
    private var backend: TapBackend?
    private var render: RenderState?
    private var currentOutput: OutputInfo?
    private var overloadListener: (AudioObjectID, AudioObjectPropertyListenerBlock)?
    private var monitor: AudioDeviceMonitor?
    private var monitorToken: UUID?
    private var watchdog: DispatchSourceTimer?
    private var lastCycles = 0
    private var stalledTicks = 0
    private var restartGeneration = 0
    private var restarts = 0
    private var wakeObserver: NSObjectProtocol?
    private var provider: ProfileProvider?
    private var userBypass = false
    private var assignmentBypass = false
    private var profileID: UUID?
    private var preInsert: RenderInsert?
    private var postInsert: RenderInsert?
    private var pairProvider: PairProvider?
    /// Latest pair settings (from the provider or ``setPairs(_:)``).
    private var pairSettings: [PairSetting] = []
    /// Lane renderers by pair, kept across rebuilds (their programs survive a device restart).
    private var laneRenderers: [ChannelPair: EQRenderer] = [:]
    /// The tap of the running stream (nil while torn down), for pair notes.
    private var runningTap: TapAttempt?
    /// Pair problems from the settings alone (without notes about the running tap).
    private var settingsPairProblems: [String] = []
    /// SB4: the profile last applied with ``apply(profile:assignmentBypassed:)`` (nil after a raw ``apply(eq:alignment:profileID:)``),
    /// re-applied on a rebuild when it has subwoofers and no ``ProfileProvider`` is installed.
    private var appliedProfile: Profile?
    /// SB4: subwoofer channels of the current main program (what the next stream build allocates).
    private var plannedSubChannels: [Int] = []

    /// The tap a rebuild builds: the source actually used, its kind, the tapped stream and any fallback reason.
    struct TapAttempt {
        var source: TapSource
        var kind: TapKind
        var stream: AudioDeviceStreamChannels?
        var fallbackReason: String?
    }

    public init(configuration: Configuration = Configuration()) {
        // T82: the correction path (and only it) holds a phase-correction FIR; the capacity costs memory, not CPU,
        // until a profile with an active phase correction is applied.
        var configuration = configuration
        if configuration.renderer.maxPhaseTaps == 0 { configuration.renderer.maxPhaseTaps = EQRenderer.Configuration.enginePhaseTaps }
        self.configuration = configuration
        renderer = EQRenderer(configuration: configuration.renderer, sampleRate: 48_000)
    }

    deinit {
        // No queue.sync: deinit may run on the queue. Tear down directly (no other references remain).
        teardownIO()
        if let t = monitorToken { monitor?.removeHandler(t) }
        watchdog?.cancel()
        if let o = wakeObserver { NSWorkspaceBridge.remove(o) }
    }

    // MARK: Public API

    /// Start (or restart) the engine. Blocks until the first IO cycle ran or the watchdog fired.
    ///
    /// Follow-default mode with no device present returns normally in `.waitingForDevice`. A missing System
    /// Audio Recording permission throws ``CorrectionEngineError/systemAudioPermissionMissing(status:waitedSeconds:)``.
    public func start() throws {
        try queue.sync {
            if configuration.source.mutes && !configuration.allowPhysicalOutput {
                throw CorrectionEngineError.invalidConfiguration("a muting tap source requires allowPhysicalOutput (product mode)")
            }
            wantRunning = true
            restarts = 0
            setBase { $0.overloads = 0 }
            installMonitoring()
            do {
                try rebuild(reason: "start")
            } catch let e as CorrectionEngineError {
                // Configuration/permission problems won't fix themselves on a device event: disarm.
                switch e {
                case .systemAudioPermissionMissing, .invalidConfiguration, .physicalOutputNotAllowed:
                    stopLocked(phase: .failed(e))
                default:
                    break   // stay armed: a device change may resolve it
                }
                throw e
            }
        }
    }

    /// Stop I/O, destroy tap + aggregate, stop listening. Idempotent.
    public func stop() {
        queue.sync { stopLocked(phase: .stopped) }
    }

    /// Apply a profile (its effective stereo EQ). `nil` = flat. Crossfades on the audio thread.
    ///
    /// SB4: the profile's subwoofers that the output can render are added to the primary output (see
    /// ``subwooferPlan(for:output:pairs:)``); a change in which channels they use rebuilds the stream.
    public func apply(profile: Profile?, assignmentBypassed: Bool = false) throws {
        try queue.sync {
            appliedProfile = profile
            let rebuildNeeded = try applyMainProfileLocked(profile)
            profileID = profile?.id
            assignmentBypass = assignmentBypassed
            renderer.setBypass(userBypass || assignmentBypass)
            if rebuildNeeded { applyPairSettingsLocked(); rebuildForSubwoofers() }
        }
        publish()
    }

    /// Apply a raw stereo EQ (nil = flat) with an optional per-channel alignment (T43), tagged with an optional profile id.
    /// No subwoofers (SB4): a running stream that renders some is rebuilt without them.
    /// `phase` is the opt-in phase correction (T82; nil = none).
    public func apply(eq: StereoEQ?, alignment: ChannelAlignment = .none, phase: PhaseCorrection? = nil,
                      profileID id: UUID? = nil) throws {
        try renderer.setEQ(eq, alignment: alignment, phase: phase, profileID: id)
        queue.sync {
            profileID = id
            appliedProfile = nil
            if !plannedSubChannels.isEmpty || !(render?.subwooferChannels.isEmpty ?? true) {
                plannedSubChannels = []
                setBase { $0.subwooferProblems = [] }
                rebuildForSubwoofers()
            }
        }
        publish()
    }

    /// SB4: the subwoofers of `profile` that `output` can render, as the bass management to play (nil when there is
    /// none or none is usable), plus why any were left out. A sub is usable when its channel is on the device, is not
    /// one of the main channels or an enabled additional pair's, and no earlier sub uses it. With no usable sub the
    /// mains are not high-passed either.
    public static func subwooferPlan(for profile: Profile?, output: OutputInfo, pairs: [PairSetting])
        -> (bass: BassManagement?, problems: [String]) {
        guard let bm = profile?.bassManagement, bm.isActive else { return (nil, []) }
        var reserved = Set(output.channels)
        for p in pairs where p.enabled && p.channels.count == 2 && p.channels.allSatisfy({ $0 >= 0 && $0 < output.deviceOutputChannels }) {
            reserved.formUnion(p.channels)
        }
        let (usable, problems) = bm.usableSubwoofers(deviceOutputChannels: output.deviceOutputChannels, reserved: reserved)
        guard !usable.isEmpty else {
            return (nil, problems + ["bass management is off on \(output.name): no subwoofer output is usable"])
        }
        var b = bm
        b.subwoofers = usable
        return (b, problems)
    }

    /// Sets the primary renderer's program for `profile` with the subwoofers the current output can render (queue).
    /// Returns true when the running stream's subwoofer channels differ from those: the caller rebuilds (until then
    /// the program has no bass management, so the mains keep their bass and no channel plays the wrong signal).
    @discardableResult
    private func applyMainProfileLocked(_ profile: Profile?) throws -> Bool {
        var bass: BassManagement?
        var problems: [String] = []
        if let out = currentOutput { (bass, problems) = Self.subwooferPlan(for: profile, output: out, pairs: pairSettings) }
        let room = renderer.configuration.maxChannels - max(1, currentOutput?.channels.count ?? 2)
        if var b = bass, b.subwoofers.count > room {
            problems += b.subwoofers.dropFirst(max(0, room)).map { "\($0.displayName) is beyond the renderer's \(renderer.configuration.maxChannels) channels" }
            b.subwoofers = Array(b.subwoofers.prefix(max(0, room)))
            bass = b.isActive ? b : nil
        }
        let wanted = bass?.outputChannels ?? []
        plannedSubChannels = wanted
        setBase { $0.subwooferProblems = problems }
        if let rs = render, rs.subwooferChannels != wanted {
            try renderer.setProfile(profile)
            return true
        }
        try renderer.setProfile(profile, bassManagement: bass, mainChannels: currentOutput?.channels.count ?? 2)
        return false
    }

    /// Rebuilds the running stream right away for a changed set of subwoofer channels (queue). Not debounced: until
    /// the rebuild the old layout would play a sub channel from a program without one.
    private func rebuildForSubwoofers() {
        guard wantRunning, render != nil else { return }
        do { try rebuild(reason: "subwoofers changed") } catch {}
    }

    /// Bypass mode of the primary renderer and every pair lane (T31). Default from `configuration.renderer.bypassMode`
    /// (level-matched). Changing it while bypassed ramps the dry gain; no stream restart.
    public var bypassMode: EQRenderer.BypassMode {
        get { renderer.bypassMode }
        set {
            queue.sync {
                renderer.setBypassMode(newValue)
                for r in laneRenderers.values { r.setBypassMode(newValue) }
            }
            publish()
        }
    }

    /// User bypass (ramped; level-matched or bit-transparent per ``bypassMode``). Combined with the assignment bypass;
    /// applies to every pair.
    public var bypass: Bool {
        get { queue.sync { userBypass } }
        set {
            queue.sync {
                userBypass = newValue
                renderer.setBypass(userBypass || assignmentBypass)
                applyPairSettingsLocked()
            }
            publish()
        }
    }

    /// Set the additional pairs directly (T25; replaces the previous list). With a ``PairProvider`` installed the
    /// provider's answer replaces this on the next output change or ``refreshProfile()``. While running, profile /
    /// bypass changes crossfade and enable toggles fade (20 ms) without a stream restart, as long as the pair already
    /// has a lane; a pair without a lane triggers one debounced rebuild.
    public func setPairs(_ settings: [PairSetting]) {
        queue.sync {
            pairSettings = settings
            applyPairSettingsLocked()
        }
        publish()
    }

    /// Install the function that lists the additional pairs for an output (see ``ProfileResolver``).
    public func setPairProvider(_ provider: PairProvider?) {
        queue.sync { pairProvider = provider }
        refreshProfile()
    }

    /// The renderer of an additional pair, once it has a lane (inspection/tests).
    public func pairRenderer(channels: [Int]) -> EQRenderer? {
        guard let p = ChannelPair(channels: channels) else { return nil }
        return queue.sync { laneRenderers[p] }
    }

    /// Install (or remove, with nil) the inserts run before and after the EQ (see ``RenderInsert``, docs/host.md).
    ///
    /// * pre: runs in place on a preallocated planar copy of the tap channels, which then feeds the EQ;
    /// * post: runs in place on the device's output channels after the EQ (any stride).
    ///
    /// While running there is no stream restart: the new inserts are prepared at the current rate/channels on the
    /// engine queue and handed to the IO thread through a lock-free mailbox; replaced inserts' owners are released
    /// only after the IO thread has adopted the new pair. If inserts are already running, the IO thread is first
    /// switched to "no inserts" (a cycle or two of EQ only) so that no insert is ever re-prepared while it renders;
    /// if the IO thread does not confirm that in time (stalled device), the stream is rebuilt instead.
    /// An insert whose `prepare` throws is left out and reported in ``Status/insertError``.
    public func setInserts(pre: RenderInsert?, post: RenderInsert?) {
        queue.sync {
            preInsert = pre
            postInsert = post
            guard let rs = render else {
                setBase { $0.hasPreInsert = pre != nil; $0.hasPostInsert = post != nil; $0.insertError = nil }
                return
            }
            let wait = max(0.05, 4 * Double(max(rs.bufferFrames, 512)) / max(1, rs.sampleRate))
            if !rs.activeOwners.isEmpty && (pre != nil || post != nil) {
                let g = rs.mailbox.post(.empty)
                guard rs.mailbox.waitForAdoption(g, timeout: wait) else {
                    do { try rebuild(reason: "inserts changed (IO thread did not confirm the hand-off)") } catch {}
                    return
                }
                rs.activeOwners.removeAll()
                rs.retiredOwners.removeAll()
            }
            let (pair, err) = prepareInserts(sampleRate: rs.sampleRate, tapChannels: rs.scratchChannels,
                                             outChannels: rs.mainCount, maxFrames: rs.maxFrames)
            let g = rs.mailbox.post(InsertPairRT(pre: pair.pre, post: pair.post))
            rs.retiredOwners += rs.activeOwners
            rs.activeOwners = [pair.pre?.owner, pair.post?.owner].compactMap { $0 }
            rs.setInsertLatency(pre: pair.pre, post: pair.post)
            // Wait (bounded) for the IO thread to switch so the old owners can be released here, never on it.
            if rs.mailbox.waitForAdoption(g, timeout: wait) { rs.retiredOwners.removeAll() }
            setBase { $0.hasPreInsert = pair.pre != nil; $0.hasPostInsert = pair.post != nil; $0.insertError = err }
        }
        publish()
    }

    /// Prepares the stored inserts (engine queue, the inserts not running). Failures leave that insert out.
    private func prepareInserts(sampleRate: Double, tapChannels: Int, outChannels: Int, maxFrames: Int)
        -> (pair: (pre: RenderInsert?, post: RenderInsert?), error: String?) {
        var errors: [String] = []
        var pre = preInsert, post = postInsert
        if let p = pre {
            do { try p.prepare(sampleRate, tapChannels, maxFrames) } catch { pre = nil; errors.append("pre-EQ insert: \(error)") }
        }
        if let p = post {
            do { try p.prepare(sampleRate, outChannels, maxFrames) } catch { post = nil; errors.append("post-EQ insert: \(error)") }
        }
        return ((pre, post), errors.isEmpty ? nil : errors.joined(separator: "; "))
    }

    /// Install the function that picks a profile for an output (see ``ProfileResolver``). It is consulted
    /// before I/O starts on every new output and by ``refreshProfile()``.
    public func setProfileProvider(_ provider: ProfileProvider?) {
        queue.sync { self.provider = provider }
        refreshProfile()
    }

    /// Re-run the profile provider for the current output (e.g. after the profile store changed).
    public func refreshProfile() {
        queue.async { [weak self] in
            guard let self, let out = self.currentOutput else { return }
            self.applyProvider(for: out)
            self.publish()
        }
    }

    /// Current status (live counters merged in).
    public var status: Status {
        var s = statusLock.withLock { base }
        if let r = statusLock.withLock({ liveRender }) { r.merge(into: &s) }
        let st = renderer.statistics()
        s.limitedFrames = st.limitedFrames
        s.bypassed = renderer.isBypassed
        s.bypassMode = renderer.bypassMode
        s.phaseCorrectionSkipped = renderer.phaseCorrectionSkippedReason
        s.bypassGainDB = renderer.bypassGainDB(channel: 0)
        s.activeProfileID = renderer.activeProfileID
        if let r = statusLock.withLock({ liveRender }) {
            // T75: drained here (UI polls and every watchdog tick); a new output, profile or bypass state restarts
            // the integration.
            s.outputLoudness = loudnessMeter.update(
                from: r.loudness,
                key: LoudnessMeter.ProgrammeKey(outputUID: s.output?.uid, profileID: s.activeProfileID, bypassed: s.bypassed))
        }
        return s
    }

    /// T75: restarts the integrated loudness (LUFS-I) of the output (the monitor's "Reset"). Momentary and short-term
    /// keep running.
    public func resetOutputLoudness() {
        loudnessMeter.reset()
        publish()
    }

    /// Register a status callback (runs on a private serial queue). Returns a token for ``removeStatusHandler(_:)``.
    @discardableResult
    public func addStatusHandler(_ handler: @escaping @Sendable (Status) -> Void) -> UUID {
        let t = UUID()
        statusLock.withLock { handlers[t] = handler }
        let s = status
        notifyQueue.async { handler(s) }
        return t
    }

    public func removeStatusHandler(_ token: UUID) {
        _ = statusLock.withLock { handlers.removeValue(forKey: token) }
    }

    /// Status changes as an `AsyncStream` (phase/device/profile changes plus a refresh every watchdog tick).
    public func statusUpdates() -> AsyncStream<Status> {
        AsyncStream(bufferingPolicy: .bufferingNewest(16)) { cont in
            let t = self.addStatusHandler { cont.yield($0) }
            cont.onTermination = { [weak self] _ in self?.removeStatusHandler(t) }
        }
    }

    // MARK: Internals (queue)

    private var liveRender: RenderState?   // guarded by statusLock (read from any thread)

    private func setBase(_ body: (inout Status) -> Void) {
        statusLock.withLock { body(&base) }
    }

    private func publish() {
        let s = status
        let hs = statusLock.withLock { Array(handlers.values) }
        notifyQueue.async { for h in hs { h(s) } }
    }

    private func stopLocked(phase: Phase) {
        wantRunning = false
        restartGeneration += 1
        teardownIO()
        if let t = monitorToken { monitor?.removeHandler(t) }
        monitorToken = nil
        monitor = nil
        watchdog?.cancel()
        watchdog = nil
        if let o = wakeObserver { NSWorkspaceBridge.remove(o); wakeObserver = nil }
        currentOutput = nil
        setBase { $0.phase = phase; $0.output = nil }
        publish()
    }

    private func teardownIO() {
        if let (id, block) = overloadListener {
            var a = EHAL.addr(kAudioDeviceProcessorOverload)
            AudioObjectRemovePropertyListenerBlock(id, &a, queue, block)
            overloadListener = nil
        }
        backend?.invalidate()
        backend = nil
        runningTap = nil
        statusLock.withLock { liveRender = nil }
        render = nil      // IOProc destroyed above, safe to free
        setBase { $0.subwooferChannels = [] }
    }

    private func installMonitoring() {
        if monitor == nil {
            let m = AudioDeviceMonitor()
            monitor = m
            monitorToken = m.addHandler { [weak self] e in self?.queue.async { self?.handle(e) } }
        }
        if watchdog == nil, configuration.watchdogInterval > 0 {
            let t = DispatchSource.makeTimerSource(queue: queue)
            t.schedule(deadline: .now() + configuration.watchdogInterval, repeating: configuration.watchdogInterval)
            t.setEventHandler { [weak self] in self?.watchdogTick() }
            t.resume()
            watchdog = t
        }
        if wakeObserver == nil {
            wakeObserver = NSWorkspaceBridge.observeWake { [weak self] in
                self?.queue.async { self?.scheduleRestart("system woke from sleep") }
            }
        }
    }

    private func handle(_ e: AudioDeviceEvent) {
        guard wantRunning else { return }
        switch e {
        case .defaultOutputChanged:
            if configuration.output == .followDefault { scheduleRestart("default output changed") }
        case let .sampleRateChanged(uid, rate):
            if uid == currentOutput?.uid, rate != statusLock.withLock({ base.sampleRate }) {
                scheduleRestart("output sample rate changed to \(rate)")
            }
        case let .dataSourceChanged(uid, isInput, name):
            if !isInput, uid == currentOutput?.uid { scheduleRestart("output data source changed to \(name ?? "?")") }
        case .deviceListChanged:
            let target: String? = {
                switch configuration.output {
                case .followDefault: return AudioDevice.defaultOutput()?.uid
                case let .device(uid): return uid
                }
            }()
            let present = target.map { AudioDevice.lookup(uid: $0) != nil } ?? false
            if let cur = currentOutput, AudioDevice.lookup(uid: cur.uid) == nil {
                teardownIO()
                currentOutput = nil
                setBase { $0.phase = .waitingForDevice; $0.output = nil }
                publish()
                if present { scheduleRestart("output device removed") }
            } else if present {
                switch statusLock.withLock({ base.phase }) {
                case .waitingForDevice, .failed: scheduleRestart("device list changed")
                default: break
                }
            }
        case .defaultInputChanged, .defaultSystemOutputChanged:
            break
        }
    }

    private func scheduleRestart(_ reason: String) {
        guard wantRunning else { return }
        restartGeneration += 1
        let g = restartGeneration
        queue.asyncAfter(deadline: .now() + configuration.restartDelay) { [weak self] in
            guard let self, self.wantRunning, g == self.restartGeneration else { return }
            do { try self.rebuild(reason: reason) } catch {}   // phase already reflects the failure
        }
    }

    private func watchdogTick() {
        guard wantRunning else { return }
        if case .running = statusLock.withLock({ base.phase }), let b = backend {
            let c = b.cycles
            if c == lastCycles { stalledTicks += 1 } else { stalledTicks = 0 }
            lastCycles = c
            if stalledTicks >= 2 {
                stalledTicks = 0
                scheduleRestart("IO stalled (no cycles for \(2 * configuration.watchdogInterval) s)")
            }
        }
        publish()
    }

    private func resolveOutputDevice() throws -> AudioDevice? {
        switch configuration.output {
        case .followDefault:
            return AudioDevice.defaultOutput()
        case let .device(uid):
            return AudioDevice.lookup(uid: uid)
        }
    }

    /// Reason given when the output is the driver's visible "Roomtone Output" (T23).
    public static let virtualOutputRefusalReason =
        "it is Roomtone's own virtual output; the fallback path that would process audio sent to it is not built, "
        + "so correcting into it would only feed silence back. Select your real output device (e.g. the audio interface or speakers)"

    /// Why the engine refuses to render to `uid`, for outputs refused by identity alone (currently only
    /// `RoomtoneVirtualDevice.outputUID`, whose fallback consumer doesn't exist yet). nil = not refused here.
    public static func outputRefusalReason(forUID uid: String) -> String? {
        uid == RoomtoneVirtualDevice.outputUID ? virtualOutputRefusalReason : nil
    }

    private func validate(_ dev: AudioDevice) throws {
        if let reason = Self.outputRefusalReason(forUID: dev.uid) {
            throw CorrectionEngineError.unsupportedOutputDevice(uid: dev.uid, reason: reason)
        }
        guard dev.outputChannels > 0 else {
            throw CorrectionEngineError.unsupportedOutputDevice(uid: dev.uid, reason: "device has no output channels")
        }
        if dev.isAggregate {
            throw CorrectionEngineError.unsupportedOutputDevice(
                uid: dev.uid, reason: "aggregate / multi-output devices can't be nested in the tap aggregate")
        }
        if !dev.isVirtual && !configuration.allowPhysicalOutput {
            throw CorrectionEngineError.physicalOutputNotAllowed(uid: dev.uid, name: dev.name)
        }
        if let pid = dev.hogModeOwnerPID, pid != getpid() {
            throw CorrectionEngineError.outputDeviceHogged(uid: dev.uid, ownerPID: pid)
        }
    }

    /// The RTAudio tap options for the configured source.
    /// `stream` is the output stream index for `.outputDeviceStream` (ignored by the other sources).
    static func tapOptions(for source: TapSource, outputDeviceUID: String, stream: Int = 0) throws -> SystemAudioTap.Options {
        switch source {
        case let .global(mute, excluded):
            return .init(mono: false, excludeCurrentProcess: true, excludedPIDs: excluded, muteBehavior: mute,
                         name: "Roomtone Correction Tap")
        case let .outputDeviceOnly(mute):
            return .init(mono: false, excludeCurrentProcess: true, muteBehavior: mute,
                         name: "Roomtone Correction Tap (device)", deviceUID: outputDeviceUID)
        case let .outputDeviceStream(mute, excluded):
            return .init(mono: false, excludeCurrentProcess: true, excludedPIDs: excluded, muteBehavior: mute,
                         name: "Roomtone Correction Tap (stream)", deviceUID: outputDeviceUID, stream: max(0, stream))
        case let .processes(pids, deviceUID, stream):
            guard pids.contains(where: { SystemAudioTap.processObject(pid: $0) != nil }) else {
                throw CorrectionEngineError.invalidConfiguration("none of pids \(pids) is a HAL audio process yet")
            }
            return .init(mono: false, muteBehavior: .unmuted, name: "Roomtone Correction Tap (processes)",
                         includedPIDs: pids, deviceUID: deviceUID, stream: deviceUID == nil ? nil : max(0, stream))
        }
    }

    private func makeBackend(_ attempt: TapAttempt, output dev: AudioDevice) throws -> TapBackend {
        do {
            return try SystemTapBackend(options: Self.tapOptions(for: attempt.source, outputDeviceUID: dev.uid,
                                                                 stream: attempt.stream?.index ?? 0))
        } catch let e as CorrectionEngineError {
            throw e
        } catch {
            throw CorrectionEngineError.coreAudio("creating \(attempt.kind.rawValue) process tap: \(error)")
        }
    }

    /// The tap to try first for `dev` (T49): the configured source, with `.outputDeviceStream` resolved to the stream
    /// carrying the main channels (or the global fallback when there is none).
    private func plannedTap(for dev: AudioDevice, mainChannels: [Int]) -> TapAttempt {
        guard case let .outputDeviceStream(mute, excluded) = configuration.source else {
            return TapAttempt(source: configuration.source, kind: configuration.source.kind)
        }
        switch Self.streamTapPlan(mainChannels: mainChannels, streams: dev.outputStreams()) {
        case let .stream(s):
            return TapAttempt(source: configuration.source, kind: .outputDeviceStream, stream: s)
        case let .fallback(reason):
            return Self.globalFallback(mute: mute, excludedPIDs: excluded, reason: reason)
        }
    }

    static func globalFallback(mute: SystemAudioTap.MuteBehavior, excludedPIDs: [pid_t], reason: String) -> TapAttempt {
        TapAttempt(source: .global(mute: mute, excludedPIDs: excludedPIDs), kind: .global, stream: nil, fallbackReason: reason)
    }

    /// Builds tap + render state for `attempt` and starts the aggregate (at the aggregate's real rate). On success the
    /// backend and render state are installed; on failure everything built here is torn down by the caller.
    private func startIO(_ attempt: TapAttempt, output dev: AudioDevice, info out: OutputInfo)
        throws -> (backend: TapBackend, render: RenderState, inserts: (pair: (pre: RenderInsert?, post: RenderInsert?), error: String?)) {
        let channels = out.channels
        let b = try makeBackend(attempt, output: dev)
        if let s = attempt.stream, b.tapChannelCount != s.channelCount {
            b.invalidate()
            throw CorrectionEngineError.coreAudio(
                "device-stream tap has \(b.tapChannelCount) channels, output stream \(s.index) has \(s.channelCount)")
        }
        let tapMap = attempt.stream.map { RenderState.TapMap(firstDeviceChannel: $0.firstChannel, channelCount: $0.channelCount) }
        var rate = dev.nominalSampleRate > 0 ? dev.nominalSampleRate : b.tapSampleRate
        try? renderer.setSampleRate(rate)
        let lanePairs = planLanes(for: out).lanes
        let lanes = lanePairs.map { p -> RenderState.Lane in
            let r = laneRenderer(for: p)
            try? r.setSampleRate(rate)
            let s = pairSettings.first { $0.channels == p.channels }
            return RenderState.Lane(renderer: r, pair: p, enabled: s?.enabled ?? false,
                                    ownInput: (s?.input ?? .ownChannels) == .ownChannels)
        }
        let maxFrames = max(RenderState.defaultMaxFrames, 2 * (configuration.ioBufferFrames ?? 0))
        // Mapped (device-stream) taps feed the main path (and the pre insert) with the main channels' tap channels only.
        let tapCh = tapMap == nil ? max(1, b.tapChannelCount) : channels.count
        var prepared = prepareInserts(sampleRate: rate, tapChannels: tapCh, outChannels: channels.count, maxFrames: maxFrames)
        let rs = RenderState(renderer: renderer, outputChannels: channels, subwooferChannels: plannedSubChannels,
                             sampleRate: rate, tapChannels: tapCh,
                             maxFrames: maxFrames,
                             inserts: InsertPairRT(pre: prepared.pair.pre, post: prepared.pair.post), lanes: lanes,
                             tapMap: tapMap)
        rs.activeOwners = [prepared.pair.pre?.owner, prepared.pair.post?.owner].compactMap { $0 }
        rs.setInsertLatency(pre: prepared.pair.pre, post: prepared.pair.post)
        let block = rs.makeBlock()
        do {
            try b.start(outputDeviceUID: dev.uid, timeout: configuration.aggregateTimeout,
                        bufferFrames: configuration.ioBufferFrames, render: block)
        } catch {
            b.invalidate()
            throw CorrectionEngineError.coreAudio("starting \(attempt.kind.rawValue) tap aggregate on \(dev.name): \(error)")
        }
        backend = b
        render = rs
        // The aggregate runs at the output's rate; if it differs from the snapshot, restart once at the real rate
        // (inserts must be re-prepared with the stream stopped).
        if let aggRate = b.aggregateSampleRate, aggRate > 0, aggRate != rate {
            b.stop()
            rate = aggRate
            try? renderer.setSampleRate(rate)
            for l in lanes { try? l.renderer.setSampleRate(rate) }
            rs.setSampleRate(rate)
            prepared = prepareInserts(sampleRate: rate, tapChannels: tapCh, outChannels: channels.count, maxFrames: maxFrames)
            _ = rs.mailbox.post(InsertPairRT(pre: prepared.pair.pre, post: prepared.pair.post))
            rs.mailbox.adoptNow()
            rs.activeOwners = [prepared.pair.pre?.owner, prepared.pair.post?.owner].compactMap { $0 }
            rs.setInsertLatency(pre: prepared.pair.pre, post: prepared.pair.post)
            do {
                try b.start(outputDeviceUID: dev.uid, timeout: configuration.aggregateTimeout,
                            bufferFrames: configuration.ioBufferFrames, render: block)
            } catch {
                throw CorrectionEngineError.coreAudio("restarting tap aggregate on \(dev.name) at \(rate) Hz: \(error)")
            }
        }
        return (b, rs, prepared)
    }

    /// Tear down and build tap + aggregate + IOProc for the current target output. Throws and records failures.
    private func rebuild(reason: String) throws {
        teardownIO()
        setBase {
            $0.phase = .starting; $0.lastRebuildReason = reason
            $0.tapKind = nil; $0.tapGainUnknown = false; $0.tapFallbackReason = nil; $0.tapStream = nil
        }
        publish()
        do {
            guard let dev = try resolveOutputDevice() else {
                currentOutput = nil
                setBase { $0.phase = .waitingForDevice; $0.output = nil }
                publish()
                return
            }
            try validate(dev)
            let wanted = configuration.outputChannels
                ?? (dev.outputChannels >= 2 ? dev.preferredStereoChannels : [0])
            let channels = Array(wanted.filter { $0 >= 0 && $0 < dev.outputChannels }.prefix(configuration.renderer.maxChannels))
            guard !channels.isEmpty else {
                throw CorrectionEngineError.invalidConfiguration("output channels \(wanted) not on \(dev.name) (\(dev.outputChannels) outputs)")
            }
            let out = OutputInfo(uid: dev.uid, name: dev.name, dataSource: dev.outputDataSourceName,
                                 transport: dev.transportType, isVirtual: dev.isVirtual, channels: channels,
                                 deviceOutputChannels: dev.outputChannels)
            currentOutput = out
            applyProvider(for: out)

            // T49: a device-stream tap (unity gain) first; if it can't be built or started, the global mixdown.
            var attempt = plannedTap(for: dev, mainChannels: channels)
            var started: (backend: TapBackend, render: RenderState, inserts: (pair: (pre: RenderInsert?, post: RenderInsert?), error: String?))
            do {
                started = try startIO(attempt, output: dev, info: out)
            } catch let e as CorrectionEngineError {
                guard attempt.kind == .outputDeviceStream, case let .outputDeviceStream(mute, excluded) = configuration.source else { throw e }
                teardownIO()
                attempt = Self.globalFallback(mute: mute, excludedPIDs: excluded, reason: "device-stream tap failed: \(e)")
                started = try startIO(attempt, output: dev, info: out)
            }
            let b = started.backend, rs = started.render, prepared = started.inserts
            runningTap = attempt
            setBase {
                $0.hasPreInsert = prepared.pair.pre != nil
                $0.hasPostInsert = prepared.pair.post != nil
                $0.insertError = prepared.error
                $0.tapKind = attempt.kind
                $0.tapGainUnknown = !attempt.kind.isUnityGain
                $0.tapFallbackReason = attempt.fallbackReason
                $0.tapStream = attempt.stream
            }
            publishPairProblemsLocked()
            // Permission state comes from the first-cycle watchdog alone: without System Audio Recording the HAL never
            // calls the IOProc. The TCC status string is diagnostic (`unknown` in release builds, where RTAudio's
            // private preflight is disabled).
            guard b.waitForFirstCycle(timeout: configuration.firstCycleTimeout) else {
                teardownIO()
                let p = AudioPermissions.systemAudioCapture()
                let err: CorrectionEngineError = p == .authorized
                    ? .noAudioCycles(waitedSeconds: configuration.firstCycleTimeout)
                    : .systemAudioPermissionMissing(status: p.rawValue, waitedSeconds: configuration.firstCycleTimeout)
                throw err
            }
            if let agg = b.aggregateID {
                let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in self?.setBase { $0.overloads += 1 } }
                var a = EHAL.addr(kAudioDeviceProcessorOverload)
                if AudioObjectAddPropertyListenerBlock(agg, &a, queue, block) == noErr { overloadListener = (agg, block) }
            }
            rs.bufferFrames = b.bufferFrameSize ?? 0
            let lat = dev.latency(input: false)
            rs.outputDeviceFrames = lat.total
            restarts += 1
            lastCycles = 0
            stalledTicks = 0
            statusLock.withLock { liveRender = rs }
            setBase {
                $0.phase = .running
                $0.output = out
                $0.sampleRate = rs.sampleRate
                $0.tapSampleRate = b.tapSampleRate
                $0.tapChannels = b.tapChannelCount
                $0.restarts = restarts
                $0.subwooferChannels = rs.subwooferChannels
            }
            publish()
        } catch let e as CorrectionEngineError {
            teardownIO()
            setBase { $0.phase = .failed(e) }
            publish()
            throw e
        }
    }

    private func applyProvider(for out: OutputInfo) {
        // Pairs first: enabled pairs take precedence over subwoofers on the same channels (SB4).
        if let pairProvider { pairSettings = pairProvider(out) }
        var rebuildNeeded = false
        if let provider {
            let (p, byp) = provider(out)
            do { rebuildNeeded = try applyMainProfileLocked(p) } catch {
                plannedSubChannels = []
                rebuildNeeded = !(render?.subwooferChannels.isEmpty ?? true)
                try? renderer.setProfile(nil)
            }
            profileID = p?.id
            assignmentBypass = byp
            renderer.setBypass(userBypass || assignmentBypass)
        } else if let p = appliedProfile, p.bassManagement?.isActive == true {
            rebuildNeeded = (try? applyMainProfileLocked(p)) ?? false
        }
        applyPairSettingsLocked()
        if rebuildNeeded { rebuildForSubwoofers() }
    }

    /// The lanes (additional pairs) to allocate for an output: valid requested pairs first, then the device's other
    /// aligned pairs, up to `maxAdditionalPairs`, never overlapping the primary or each other. Also returns problems.
    private func planLanes(for out: OutputInfo) -> (lanes: [ChannelPair], problems: [String]) {
        var lanes: [ChannelPair] = []
        var used = Set(out.channels)
        let subs = Set(plannedSubChannels)   // SB4: no lane over a subwoofer (an idle lane would pass its channels through)
        var problems: [String] = []
        let cap = configuration.maxAdditionalPairs
        for s in pairSettings {
            if let why = Self.pairProblem(s.channels, deviceOutputChannels: out.deviceOutputChannels, primary: out.channels) {
                problems.append(why); continue
            }
            let p = ChannelPair(channels: s.channels)!
            if lanes.contains(p) { continue }
            if subs.contains(p.left) || subs.contains(p.right) {
                problems.append("pair \(p.displayName) overlaps a subwoofer"); continue
            }
            if used.contains(p.left) || used.contains(p.right) {
                problems.append("pair \(p.displayName) overlaps another pair"); continue
            }
            guard lanes.count < cap else { problems.append("pair \(p.displayName): more than \(cap) additional pairs"); continue }
            lanes.append(p); used.insert(p.left); used.insert(p.right)
        }
        for p in ChannelPair.pairs(outputChannels: out.deviceOutputChannels) where lanes.count < cap {
            if used.contains(p.left) || used.contains(p.right) || subs.contains(p.left) || subs.contains(p.right) { continue }
            lanes.append(p); used.insert(p.left); used.insert(p.right)
        }
        return (lanes, problems)
    }

    private func laneRenderer(for p: ChannelPair) -> EQRenderer {
        if let r = laneRenderers[p] { return r }
        var cfg = configuration.renderer
        cfg.maxChannels = 2
        cfg.bypassMode = renderer.bypassMode
        let r = EQRenderer(configuration: cfg, sampleRate: renderer.sampleRate)
        laneRenderers[p] = r
        return r
    }

    /// Pushes `pairSettings` to the lane renderers and the IO thread's per-lane enable targets (queue). Pairs without a
    /// lane in the running stream schedule a rebuild.
    private func applyPairSettingsLocked() {
        var statuses: [PairStatus] = []
        var problems: [String] = []
        var needRebuild = false
        let out = currentOutput
        let rs = render
        var enabledByPair: [ChannelPair: Bool] = [:]
        var ownByPair: [ChannelPair: Bool] = [:]
        let plannable = Set(out.map { planLanes(for: $0).lanes } ?? [])
        for s in pairSettings {
            guard let p = ChannelPair(channels: s.channels) else {
                problems.append("pair \(s.channels) is not two channels"); continue
            }
            if let out, let why = Self.pairProblem(s.channels, deviceOutputChannels: out.deviceOutputChannels, primary: out.channels) {
                problems.append(why); continue
            }
            let r = laneRenderer(for: p)
            do { try r.setProfile(s.profile) } catch {
                problems.append("pair \(p.displayName): \(error)"); try? r.setProfile(nil)
            }
            r.setBypass(userBypass || s.bypassed)
            enabledByPair[p] = s.enabled
            ownByPair[p] = s.input == .ownChannels
            if let rs, s.enabled, plannable.contains(p), rs.laneIndex(of: p) == nil { needRebuild = true }
            statuses.append(PairStatus(channels: s.channels, enabled: s.enabled, profileID: s.profile?.id,
                                       bypassed: userBypass || s.bypassed))
        }
        // Inputs before targets: a lane switched on in the same call starts on the right input.
        rs?.setLaneInputs { ownByPair[$0] ?? true }
        rs?.setLaneTargets { enabledByPair[$0] ?? false }
        if let out { problems += planLanes(for: out).problems.filter { !problems.contains($0) } }
        statuses.sort { ($0.channels.first ?? 0) < ($1.channels.first ?? 0) }
        settingsPairProblems = problems
        setBase { $0.pairs = statuses }
        publishPairProblemsLocked()
        if needRebuild { scheduleRestart("channel pairs changed") }
    }

    /// `Status.pairProblems` = the settings' problems + notes about what the running tap can serve (queue).
    private func publishPairProblemsLocked() {
        let notes = runningTap.map { Self.pairTapNotes(pairSettings, tap: $0, primary: currentOutput?.channels ?? []) } ?? []
        let all = settingsPairProblems + notes.filter { !settingsPairProblems.contains($0) }
        setBase { $0.pairProblems = all }
    }

    /// Notes for enabled pairs the running tap can't serve as asked (T49): pairs off the tapped stream (their apps'
    /// audio is not tapped, so it keeps playing uncorrected next to what the pair renders) and own-channel pairs that
    /// fall back to the main mix because the tap has no channels of theirs (a mixdown or another stream).
    static func pairTapNotes(_ settings: [PairSetting], tap: TapAttempt, primary: [Int]) -> [String] {
        var notes: [String] = []
        for s in settings where s.enabled {
            guard let p = ChannelPair(channels: s.channels), p.isWellFormed,
                  !primary.contains(p.left), !primary.contains(p.right) else { continue }
            if let st = tap.stream {
                if !(st.contains(p.left) && st.contains(p.right)) {
                    var n = "pair \(p.displayName) is not on the tapped output stream (outputs "
                        + "\(st.firstChannel + 1)–\(st.firstChannel + st.channelCount)): audio apps send there is not tapped and plays uncorrected"
                    if s.input == .ownChannels { n += "; the pair plays the main mix instead of its own channels" }
                    notes.append(n)
                }
            } else if s.input == .ownChannels {
                notes.append("pair \(p.displayName) plays the main mix: the running \(tap.kind.rawValue) tap has no channels of its own")
            }
        }
        return notes
    }
}

// MARK: - Realtime render state

/// Preallocated per-stream state captured by the IOProc block. Counters are plain word stores from the IO
/// thread, read racily by the status getter (values may be one cycle stale; never torn on arm64/x86_64).
final class RenderState: @unchecked Sendable {
    struct Stats {
        var cycles = 0
        var loadEWMA = 0.0
        var peakLoad = 0.0
        var late = 0
        var ioDelta = 0.0
        var lastFrames = 0
    }

    static let maxInputs = 64
    static let defaultMaxFrames = 4096
    /// Meter time constant (peak decay and RMS averaging).
    static let meterSeconds = 0.3
    /// Time constant of the fast RMS (T72: the menu-bar needle's own VU ballistics do the integrating).
    static let fastMeterSeconds = 0.05
    /// Strong owner; the IO path goes through `rendererRef._withUnsafeGuaranteedRef`, which costs no retain/release.
    let renderer: EQRenderer
    private let rendererRef: Unmanaged<EQRenderer>
    /// Device channels written by the primary renderer: the main channels, then the subwoofers (SB4).
    let outChannels: UnsafeMutablePointer<Int>
    let outCount: Int
    /// Main channels (the first `mainCount` of `outChannels`); inserts, loudness and spectrum see only these.
    let mainCount: Int
    /// Device channels written as subwoofers (SB4).
    var subwooferChannels: [Int] { (mainCount..<outCount).map { outChannels[$0] } }
    let inPtrs: UnsafeMutablePointer<EQChannelPointer>
    let outPtrs: UnsafeMutablePointer<EQChannelPointer>
    let inSlice: UnsafeMutablePointer<EQChannelPointer>
    let outSlice: UnsafeMutablePointer<EQChannelPointer>
    /// Planar scratch for the pre-EQ insert: `scratchChannels × maxFrames`.
    let scratch: UnsafeMutablePointer<Float>
    let scratchPtrs: UnsafeMutablePointer<EQChannelPointer>
    let scratchChannels: Int
    let maxFrames: Int
    let meterPeak: UnsafeMutablePointer<Float>
    let meterMS: UnsafeMutablePointer<Float>
    let meterFastMS: UnsafeMutablePointer<Float>
    /// T76: true-peak meter (held, 300 ms decay) and the per-slice scratch it is computed into.
    let meterTruePeak: UnsafeMutablePointer<Float>
    private let truePeakSlice: UnsafeMutablePointer<Float>
    private let truePeak: TruePeakState
    private let truePeakRT: TruePeakRT
    /// T56: mono sum of the main output after the post insert, for the live spectrum (written only while polled).
    let spectrum = SpectrumRing()
    private let spectrumRT: SpectrumRingRT
    /// T75: K-weighting and 100 ms loudness sub-blocks of the main output (always on; see `Loudness.swift`).
    let loudness: LoudnessRing
    private let loudnessRT: LoudnessRingRT
    let stats: UnsafeMutablePointer<Stats>
    let rate: UnsafeMutablePointer<Double>
    let mailbox: InsertMailbox
    /// IO-thread view of the mailbox's raw storage (no class access on the IO thread).
    private let mailboxRef: Unmanaged<InsertMailbox>
    private let activePair: UnsafeMutablePointer<InsertPairRT>
    let ticksToNanos: Double
    var bufferFrames = 0
    var outputDeviceFrames = 0
    private let controlLock = NSLock()
    private var _insertLatency: () -> Int = { 0 }
    /// Insert latency (control side; read when status is merged).
    var insertFrames: Int {
        get { controlLock.withLock { _insertLatency } () }
        set { controlLock.withLock { _insertLatency = { newValue } } }
    }
    /// Live insert latency from the inserts in use.
    func setInsertLatency(pre: RenderInsert?, post: RenderInsert?) {
        controlLock.withLock { _insertLatency = { (pre?.currentLatencyFrames ?? 0) + (post?.currentLatencyFrames ?? 0) } }
    }
    /// Owners of the inserts the IO thread may be calling (control side only).
    var activeOwners: [AnyObject] = []
    /// Owners of replaced inserts whose adoption was not confirmed yet (released with the render state).
    var retiredOwners: [AnyObject] = []
    var sampleRate: Double { rate.pointee }

    /// An additional stereo pair (T25): its own renderer writing `pair`'s two channels.
    struct Lane {
        var renderer: EQRenderer
        var pair: ChannelPair
        /// Initial state (no fade-in at stream start).
        var enabled: Bool
        /// Initial input (T49): the pair's own tap channels (when the tap has them) instead of the main input.
        var ownInput: Bool = false
    }

    /// Channel layout of a device-stream tap (T49): tap channel k = device output channel `firstDeviceChannel + k`.
    /// With a map, the main path reads the tap channels of its own output channels, lanes on the stream can read
    /// theirs, and every other tap channel is copied unchanged to its device channel (the tap is muted, so anything
    /// not written would be lost). Without a map (mixdown taps), the IO cycle is the T25 one.
    struct TapMap: Equatable {
        var firstDeviceChannel: Int
        var channelCount: Int
    }

    /// Mapped (device-stream) tap.
    let mapped: Bool
    /// Mapped: tap channel feeding main output k (−1 = not in the stream).
    private let mainTap: UnsafeMutablePointer<Int>
    /// Mapped: tap channels of lane l's left/right at [2l], [2l+1] (−1 = not in the stream).
    private let laneTap: UnsafeMutablePointer<Int>
    /// Input per lane, written by the control side (1 = own tap channels, 0 = main input; plain word stores).
    private let laneOwn: UnsafeMutablePointer<Int>
    /// Per-cycle pointers to lane l's own tap channels at [2l], [2l+1]; `laneTapValid[l]` = both present.
    private let laneIn: UnsafeMutablePointer<EQChannelPointer>
    private let laneTapValid: UnsafeMutablePointer<Int>
    private let laneDrySlice: UnsafeMutablePointer<EQChannelPointer>
    /// Mapped: tap channels nobody renders, copied to device channels `passOut[j]` from tap channel `passTap[j]`.
    private let passTap: UnsafeMutablePointer<Int>
    private let passOut: UnsafeMutablePointer<Int>
    let passCount: Int
    private let passInPtr: UnsafeMutablePointer<EQChannelPointer>
    private let passOutPtr: UnsafeMutablePointer<EQChannelPointer>
    private let passValid: UnsafeMutablePointer<Int>

    /// Sets every lane's input (control side; 1 = own channels when the tap has them).
    func setLaneInputs(_ own: (ChannelPair) -> Bool) {
        for l in 0..<laneCount { laneOwn[l] = own(lanePairs[l]) ? 1 : 0 }
    }

    func laneOwnInput(_ p: ChannelPair) -> Bool { laneIndex(of: p).map { laneOwn[$0] != 0 } ?? false }

    /// Device channels passed through unchanged (inspection/tests).
    var passthroughChannels: [Int] { (0..<passCount).map { passOut[$0] } }

    /// Lane renderers (strong owners, control side only).
    let laneOwners: [EQRenderer]
    let lanePairs: [ChannelPair]
    let laneCount: Int
    /// IO-thread renderer references (no retain/release when used via `_withUnsafeGuaranteedRef`).
    private let laneRefs: UnsafeMutablePointer<Unmanaged<EQRenderer>>
    /// Device channel of lane l's left/right at [2l], [2l+1].
    private let laneChannels: UnsafeMutablePointer<Int>
    /// Enable target per lane (1 / 0), written by the control side (plain word stores).
    private let laneTarget: UnsafeMutablePointer<Float>
    /// Current fade gain per lane (IO thread).
    private let laneGain: UnsafeMutablePointer<Float>
    private let lanePeak: UnsafeMutablePointer<Float>
    /// Per-cycle output pointers of every lane (2 per lane; base nil-equivalent tracked in `laneValid`).
    private let laneOut: UnsafeMutablePointer<EQChannelPointer>
    private let laneValid: UnsafeMutablePointer<Int>
    private let laneSlice: UnsafeMutablePointer<EQChannelPointer>
    /// Enable/disable fade length.
    static let laneFadeSeconds = 0.02

    func laneIndex(of p: ChannelPair) -> Int? { lanePairs.firstIndex(of: p) }

    func laneTargetIsOn(_ p: ChannelPair) -> Bool { laneIndex(of: p).map { laneTarget[$0] > 0 } ?? false }

    /// Sets every lane's enable target (control side; the IO thread fades towards it).
    func setLaneTargets(_ enabled: (ChannelPair) -> Bool) {
        for l in 0..<laneCount { laneTarget[l] = enabled(lanePairs[l]) ? 1 : 0 }
    }

    /// Per-lane enabled target and peak meter (dBFS) for status.
    func laneLevels() -> [(pair: ChannelPair, peakDBFS: Double)] {
        (0..<laneCount).map { (lanePairs[$0], Self.dbfs(lanePeak[$0])) }
    }

    init(renderer: EQRenderer, outputChannels mains: [Int], subwooferChannels: [Int] = [], sampleRate: Double,
         tapChannels: Int = 2, maxFrames: Int = RenderState.defaultMaxFrames, inserts: InsertPairRT = .empty,
         lanes: [Lane] = [], tapMap: TapMap? = nil) {
        let outputChannels = mains + subwooferChannels
        // T49 channel map (all control side, preallocated for the IO thread).
        let mapCount = min(tapMap?.channelCount ?? 0, Self.maxInputs)
        let first = tapMap?.firstDeviceChannel ?? 0
        func tapIndex(_ deviceChannel: Int) -> Int {
            let t = deviceChannel - first
            return tapMap != nil && t >= 0 && t < mapCount ? t : -1
        }
        mapped = tapMap != nil
        mainTap = .allocate(capacity: max(1, outputChannels.count))
        // SB4: subwoofers read no tap channel of their own (they are fed the mains' input); their tap channels are
        // covered below, so they are not passed through either.
        for (k, c) in outputChannels.enumerated() { mainTap[k] = k < mains.count ? tapIndex(c) : -1 }
        let lc0 = max(1, lanes.count)
        laneTap = .allocate(capacity: 2 * lc0)
        laneOwn = .allocate(capacity: lc0)
        laneIn = .allocate(capacity: 2 * lc0)
        laneTapValid = .allocate(capacity: lc0)
        laneDrySlice = .allocate(capacity: 2)
        var covered = Set(outputChannels.map(tapIndex).filter { $0 >= 0 })   // mains and subwoofers
        for (i, l) in lanes.enumerated() {
            let a = tapIndex(l.pair.left), b = tapIndex(l.pair.right)
            let both = a >= 0 && b >= 0
            laneTap[2 * i] = both ? a : -1
            laneTap[2 * i + 1] = both ? b : -1
            laneOwn[i] = l.ownInput ? 1 : 0
            laneTapValid[i] = 0
            if both { covered.insert(a); covered.insert(b) }   // lanes pass their own channels through while off
        }
        let pass = (0..<mapCount).filter { !covered.contains($0) }
        passCount = pass.count
        passTap = .allocate(capacity: max(1, pass.count))
        passOut = .allocate(capacity: max(1, pass.count))
        for (j, t) in pass.enumerated() { passTap[j] = t; passOut[j] = first + t }
        passInPtr = .allocate(capacity: max(1, pass.count))
        passOutPtr = .allocate(capacity: max(1, pass.count))
        passValid = .allocate(capacity: max(1, pass.count))
        passValid.initialize(repeating: 0, count: max(1, pass.count))

        laneOwners = lanes.map(\.renderer)
        lanePairs = lanes.map(\.pair)
        laneCount = lanes.count
        let lc = max(1, lanes.count)
        laneRefs = .allocate(capacity: lc)
        laneChannels = .allocate(capacity: 2 * lc)
        laneTarget = .allocate(capacity: lc)
        laneGain = .allocate(capacity: lc)
        lanePeak = .allocate(capacity: lc)
        laneOut = .allocate(capacity: 2 * lc)
        laneValid = .allocate(capacity: lc)
        laneSlice = .allocate(capacity: 2)
        for (i, l) in lanes.enumerated() {
            (laneRefs + i).initialize(to: Unmanaged.passUnretained(l.renderer))
            laneChannels[2 * i] = l.pair.left
            laneChannels[2 * i + 1] = l.pair.right
            laneTarget[i] = l.enabled ? 1 : 0
            laneGain[i] = l.enabled ? 1 : 0
            lanePeak[i] = 0
            laneValid[i] = 0
        }
        self.renderer = renderer
        rendererRef = Unmanaged.passUnretained(renderer)
        outCount = outputChannels.count
        mainCount = mains.count
        outChannels = .allocate(capacity: max(1, outCount))
        outChannels.initialize(from: outputChannels, count: outCount)
        inPtrs = .allocate(capacity: Self.maxInputs)
        outPtrs = .allocate(capacity: max(1, outCount))
        inSlice = .allocate(capacity: Self.maxInputs)
        outSlice = .allocate(capacity: max(1, outCount))
        self.maxFrames = max(16, maxFrames)
        scratchChannels = max(1, min(tapChannels, Self.maxInputs))
        scratch = .allocate(capacity: scratchChannels * self.maxFrames)
        scratch.initialize(repeating: 0, count: scratchChannels * self.maxFrames)
        scratchPtrs = .allocate(capacity: scratchChannels)
        for c in 0..<scratchChannels {
            (scratchPtrs + c).initialize(to: EQChannelPointer(base: scratch + c * self.maxFrames, stride: 1))
        }
        meterPeak = .allocate(capacity: max(1, outCount)); meterPeak.initialize(repeating: 0, count: max(1, outCount))
        meterMS = .allocate(capacity: max(1, outCount)); meterMS.initialize(repeating: 0, count: max(1, outCount))
        meterFastMS = .allocate(capacity: max(1, outCount)); meterFastMS.initialize(repeating: 0, count: max(1, outCount))
        meterTruePeak = .allocate(capacity: max(1, outCount)); meterTruePeak.initialize(repeating: 0, count: max(1, outCount))
        truePeakSlice = .allocate(capacity: max(1, outCount)); truePeakSlice.initialize(repeating: 0, count: max(1, outCount))
        truePeak = TruePeakState(channels: max(1, outCount), maxFrames: self.maxFrames, sampleRate: sampleRate)
        truePeakRT = truePeak.rt
        spectrumRT = spectrum.rt
        loudness = LoudnessRing(channels: max(1, outCount), sampleRate: sampleRate)
        loudnessRT = loudness.rt
        stats = .allocate(capacity: 1)
        stats.initialize(to: Stats())
        rate = .allocate(capacity: 1)
        rate.initialize(to: sampleRate)
        mailbox = InsertMailbox(initial: inserts)
        mailboxRef = Unmanaged.passUnretained(mailbox)
        activePair = mailbox.active
        var tb = mach_timebase_info_data_t()
        mach_timebase_info(&tb)
        ticksToNanos = Double(tb.numer) / Double(tb.denom)
    }

    deinit {
        outChannels.deallocate()
        inPtrs.deallocate()
        outPtrs.deallocate()
        inSlice.deallocate()
        outSlice.deallocate()
        scratch.deallocate()
        scratchPtrs.deallocate()
        meterPeak.deallocate()
        meterMS.deallocate()
        meterFastMS.deallocate()
        meterTruePeak.deallocate(); truePeakSlice.deallocate()
        stats.deallocate()
        rate.deallocate()
        laneRefs.deallocate(); laneChannels.deallocate(); laneTarget.deallocate(); laneGain.deallocate()
        lanePeak.deallocate(); laneOut.deallocate(); laneValid.deallocate(); laneSlice.deallocate()
        mainTap.deallocate(); laneTap.deallocate(); laneOwn.deallocate(); laneIn.deallocate(); laneTapValid.deallocate()
        laneDrySlice.deallocate(); passTap.deallocate(); passOut.deallocate(); passInPtr.deallocate()
        passOutPtr.deallocate(); passValid.deallocate()
    }

    /// Call with the stream stopped (the loudness filter state is cleared).
    func setSampleRate(_ r: Double) { rate.pointee = r; loudness.setSampleRate(r); truePeak.setSampleRate(r) }

    @inline(__always)
    static func channel(_ abl: UnsafeMutableAudioBufferListPointer, _ index: Int) -> EQChannelPointer? {
        var remaining = index
        for b in abl {
            let n = Int(b.mNumberChannels)
            if remaining < n {
                guard let d = b.mData?.assumingMemoryBound(to: Float.self) else { return nil }
                return EQChannelPointer(base: d + remaining, stride: n)
            }
            remaining -= n
        }
        return nil
    }

    /// The IOProc body. Captures `self` unretained: the engine destroys the IOProc before releasing it.
    func makeBlock() -> (TapIO) -> Void {
        let u = Unmanaged.passUnretained(self)
        return { io in u._withUnsafeGuaranteedRef { $0.renderCycle(io) } }
    }

    @inline(__always)
    func renderCycle(_ io: TapIO) {
        let t0 = mach_absolute_time()
        mailboxRef._withUnsafeGuaranteedRef { $0.poll() }
        let pair = activePair.pointee
        let inList = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: io.input))
        let outList = UnsafeMutableAudioBufferListPointer(io.output)
        let tapCount = min(io.tapChannelCount, Self.maxInputs)
        var nIn = 0
        var nOut = 0
        if mapped {
            // Main output k reads its own tap channel (unity, 1:1); inputs and outputs stay index-aligned.
            for k in 0..<mainCount {
                let t = mainTap[k]
                guard t >= 0, t < tapCount, let i = Self.channel(inList, io.tapFirstChannel + t),
                      let o = Self.channel(outList, outChannels[k]) else { continue }
                inPtrs[nIn] = i; outPtrs[nOut] = o; nIn += 1; nOut += 1
            }
            // SB4: subwoofer outputs follow the mains (the renderer feeds them from the main inputs).
            if nOut == mainCount {
                for k in mainCount..<outCount {
                    if let o = Self.channel(outList, outChannels[k]) { outPtrs[nOut] = o; nOut += 1 }
                }
            }
            for j in 0..<passCount {
                let t = passTap[j]
                if t < tapCount, let i = Self.channel(inList, io.tapFirstChannel + t), let o = Self.channel(outList, passOut[j]) {
                    passInPtr[j] = i; passOutPtr[j] = o; passValid[j] = 1
                } else {
                    passValid[j] = 0
                }
            }
        } else {
            for c in 0..<tapCount {
                if let p = Self.channel(inList, io.tapFirstChannel + c) { inPtrs[nIn] = p; nIn += 1 }
            }
            for k in 0..<outCount {
                if let p = Self.channel(outList, outChannels[k]) { outPtrs[nOut] = p; nOut += 1 }
            }
        }
        for l in 0..<laneCount {
            if let a = Self.channel(outList, laneChannels[2 * l]), let b = Self.channel(outList, laneChannels[2 * l + 1]) {
                laneOut[2 * l] = a; laneOut[2 * l + 1] = b; laneValid[l] = 1
            } else {
                laneValid[l] = 0
            }
            let ta = laneTap[2 * l], tb = laneTap[2 * l + 1]
            if mapped, ta >= 0, tb >= 0, ta < tapCount, tb < tapCount,
               let a = Self.channel(inList, io.tapFirstChannel + ta), let b = Self.channel(inList, io.tapFirstChannel + tb) {
                laneIn[2 * l] = a; laneIn[2 * l + 1] = b; laneTapValid[l] = 1
            } else {
                laneTapValid[l] = 0
            }
        }
        let frames = io.frameCount
        let spectrumWanted = spectrumRT.wanted(now: t0)
        if nIn > 0, nOut > 0, frames > 0 {
            var done = 0
            while done < frames {
                let n = min(maxFrames, frames - done)
                // Untouched tap channels first (bit-exact copy); a lane straddling the stream edge may overwrite one.
                for j in 0..<passCount where passValid[j] != 0 {
                    let s = passInPtr[j], d = passOutPtr[j]
                    let sb = s.base + done * s.stride, db = d.base + done * d.stride
                    for i in 0..<n { db[i * d.stride] = sb[i * s.stride] }
                }
                for c in 0..<nOut {
                    let o = outPtrs[c]
                    outSlice[c] = EQChannelPointer(base: o.base + done * o.stride, stride: o.stride)
                }
                if let preFn = pair.preFn, let preCtx = pair.preCtx {
                    let k = min(nIn, scratchChannels)
                    for c in 0..<k {
                        let src = inPtrs[c], d = scratch + c * maxFrames
                        let base = src.base + done * src.stride, st = src.stride
                        if st == 1 { d.update(from: base, count: n) } else { for i in 0..<n { d[i] = base[i * st] } }
                    }
                    preFn(preCtx, UnsafeRawPointer(scratchPtrs), k, n)
                    let (sp, op) = (scratchPtrs, outSlice)
                    rendererRef._withUnsafeGuaranteedRef {
                        $0.process(inputs: sp, inputCount: k, outputs: op, outputCount: nOut, frameCount: n)
                    }
                    if laneCount > 0 { renderLanes(inputs: sp, inputCount: k, offset: done, frames: n) }
                } else {
                    for c in 0..<nIn {
                        let src = inPtrs[c]
                        inSlice[c] = EQChannelPointer(base: src.base + done * src.stride, stride: src.stride)
                    }
                    let (ip, op) = (inSlice, outSlice)
                    rendererRef._withUnsafeGuaranteedRef {
                        $0.process(inputs: ip, inputCount: nIn, outputs: op, outputCount: nOut, frameCount: n)
                    }
                    if laneCount > 0 { renderLanes(inputs: ip, inputCount: nIn, offset: done, frames: n) }
                }
                let nMain = min(nOut, mainCount)   // SB4: inserts, loudness and spectrum see the main speakers only
                if let postFn = pair.postFn, let postCtx = pair.postCtx {
                    postFn(postCtx, UnsafeRawPointer(outSlice), nMain, n)
                }
                meter(nOut, frames: n)
                loudnessRT.process(outSlice, count: nMain, frames: n)
                if spectrumWanted { spectrumRT.write(outSlice, count: nMain, frames: n) }
                done += n
            }
        }
        let elapsed = Double(mach_absolute_time() &- t0) * ticksToNanos
        let period = Double(max(1, io.frameCount)) / max(1, rate.pointee) * 1e9
        let load = elapsed / period
        let st = stats
        st.pointee.cycles &+= 1
        st.pointee.loadEWMA += (load - st.pointee.loadEWMA) * 0.05
        if load > st.pointee.peakLoad { st.pointee.peakLoad = load }
        if load > 1 { st.pointee.late &+= 1 }
        st.pointee.ioDelta = io.outputSampleTime - io.inputSampleTime
        st.pointee.lastFrames = io.frameCount
    }

    /// Renders every enabled (or fading) lane into its pair's channels (IO thread), from the main input slice or (T49,
    /// device-stream tap, `laneOwn`) from the pair's own tap channels. Lanes run after the primary EQ and before the
    /// post insert, which only processes the primary pair.
    @inline(__always)
    private func renderLanes(inputs: UnsafeMutablePointer<EQChannelPointer>, inputCount: Int, offset: Int, frames n: Int) {
        let step = Float(1 / max(1, rate.pointee * Self.laneFadeSeconds))
        let decay = Float(exp(-Double(n) / max(1, rate.pointee * Self.meterSeconds)))
        for l in 0..<laneCount {
            let target = laneTarget[l]
            var g = laneGain[l]
            if laneValid[l] == 0 { continue }
            for c in 0..<2 {
                let o = laneOut[2 * l + c]
                laneSlice[c] = EQChannelPointer(base: o.base + offset * o.stride, stride: o.stride)
            }
            // T49: with the pair's own tap channels available, "off" means passing them through unchanged and the
            // enable fade crossfades between them and the rendered pair; without, "off" leaves the channels untouched.
            let dry = laneTapValid[l] != 0
            if dry {
                for c in 0..<2 {
                    let s = laneIn[2 * l + c]
                    laneDrySlice[c] = EQChannelPointer(base: s.base + offset * s.stride, stride: s.stride)
                }
            }
            if target == 0 && g == 0 {
                lanePeak[l] *= decay
                if dry {
                    for c in 0..<2 {
                        let s = laneDrySlice[c], d = laneSlice[c]
                        for i in 0..<n { d.base[i * d.stride] = s.base[i * s.stride] }
                    }
                }
                continue
            }
            let own = dry && laneOwn[l] != 0
            let (ls, ds) = (laneSlice, laneDrySlice)
            let src = own ? ds : inputs
            let srcCount = own ? 2 : inputCount
            (laneRefs + l).pointee._withUnsafeGuaranteedRef {
                $0.process(inputs: src, inputCount: srcCount, outputs: ls, outputCount: 2, frameCount: n)
            }
            var pk: Float = 0
            if g == target {
                for c in 0..<2 {
                    let p = laneSlice[c]
                    if g != 1 {
                        if dry {
                            let s = laneDrySlice[c], h = 1 - g
                            for i in 0..<n { p.base[i * p.stride] = p.base[i * p.stride] * g + s.base[i * s.stride] * h }
                        } else {
                            for i in 0..<n { p.base[i * p.stride] *= g }
                        }
                    }
                    for i in 0..<n { let a = abs(p.base[i * p.stride]); if a > pk { pk = a } }
                }
            } else {
                let a = laneSlice[0], b = laneSlice[1]
                let da = laneDrySlice[0], db = laneDrySlice[1]
                for i in 0..<n {
                    if g < target { g = min(target, g + step) } else if g > target { g = max(target, g - step) }
                    if dry {
                        let h = 1 - g
                        a.base[i * a.stride] = a.base[i * a.stride] * g + da.base[i * da.stride] * h
                        b.base[i * b.stride] = b.base[i * b.stride] * g + db.base[i * db.stride] * h
                    } else {
                        a.base[i * a.stride] *= g
                        b.base[i * b.stride] *= g
                    }
                    let m = max(abs(a.base[i * a.stride]), abs(b.base[i * b.stride]))
                    if m > pk { pk = m }
                }
                laneGain[l] = g
            }
            let held = lanePeak[l] * decay
            lanePeak[l] = pk > held ? pk : held
        }
    }

    /// Output meter ballistics on `outSlice` (IO thread; plain word stores).
    @inline(__always)
    private func meter(_ nOut: Int, frames n: Int) {
        let decay = Float(exp(-Double(n) / max(1, rate.pointee * Self.meterSeconds)))
        let fastDecay = Float(exp(-Double(n) / max(1, rate.pointee * Self.fastMeterSeconds)))
        for c in 0..<nOut {
            let p = outSlice[c]
            var pk: Float = 0, sum: Float = 0
            for i in 0..<n { let v = p.base[i * p.stride]; let a = abs(v); if a > pk { pk = a }; sum += v * v }
            let held = meterPeak[c] * decay
            meterPeak[c] = pk > held ? pk : held
            let ms = sum / Float(max(1, n))
            meterMS[c] = meterMS[c] * decay + ms * (1 - decay)
            meterFastMS[c] = meterFastMS[c] * fastDecay + ms * (1 - fastDecay)
        }
        // T76: true peak (BS.1770-4 Annex 2), same hold/decay as the sample peak.
        truePeakRT.process(outSlice, count: nOut, frames: n, into: truePeakSlice)
        for c in 0..<min(nOut, truePeakRT.channels) {
            let held = meterTruePeak[c] * decay, tp = truePeakSlice[c]
            meterTruePeak[c] = tp > held ? tp : held
        }
    }

    static func dbfs(_ linear: Float) -> Double {
        linear > 0 ? max(CorrectionEngine.OutputLevel.floorDB, 20 * log10(Double(linear))) : CorrectionEngine.OutputLevel.floorDB
    }

    func merge(into s: inout CorrectionEngine.Status) {
        let st = stats.pointee
        s.cycles = st.cycles
        s.callbackLoad = st.loadEWMA
        s.peakCallbackLoad = st.peakLoad
        s.lateCycles = st.late
        s.latency = CorrectionEngine.LatencyEstimate(
            ioDeltaFrames: Int(st.ioDelta.rounded()), bufferFrames: bufferFrames > 0 ? bufferFrames : st.lastFrames,
            rendererFrames: renderer.latencyFrames, outputDeviceFrames: outputDeviceFrames, insertFrames: insertFrames,
            phaseFrames: renderer.phaseLatencyFrames)
        s.outputLevel = CorrectionEngine.OutputLevel(
            peakDBFS: (0..<outCount).map { Self.dbfs(meterPeak[$0]) },
            rmsDBFS: (0..<outCount).map { Self.dbfs(meterMS[$0].squareRoot()) },
            fastRMSDBFS: (0..<outCount).map { Self.dbfs(meterFastMS[$0].squareRoot()) })
        s.outputLevel?.truePeakDBTP = (0..<outCount).map { Self.dbfs(max(meterTruePeak[$0], meterPeak[$0])) }
        for (pair, peak) in laneLevels() {
            if let i = s.pairs.firstIndex(where: { $0.channels == pair.channels }) { s.pairs[i].peakDBFS = peak }
        }
    }
}

// MARK: - Live spectrum (T56)

extension CorrectionEngine {
    /// Spectrum of what the main output pair is playing (mono sum after the EQ and post insert, i.e. the corrected
    /// output), in fractional-octave bands; nil while no stream runs. Each call keeps the IO thread copying samples
    /// for another `SpectrumRing.armSeconds`, so polling at UI rate (10–60 Hz) streams and stopping costs nothing.
    /// The first poll after an idle period reads silence for the ring's stale part. Call from any thread except the
    /// IO thread (FFT + banding run on the caller: ≈ 0.1 ms at 48 kHz).
    public func outputSpectrum(bandsPerOctave: Int = 6) -> SpectrumSnapshot? {
        guard let rs = statusLock.withLock({ liveRender }) else { return nil }
        return spectrumAnalyzer.analyze(ring: rs.spectrum, sampleRate: rs.sampleRate, bandsPerOctave: bandsPerOctave)
    }
}

extension CorrectionEngine {
    /// Output spectrum of a ``makeIOCycleBody`` body (arms its ring like ``outputSpectrum(bandsPerOctave:)``).
    @_spi(Testing)
    public static func ioCycleSpectrum(_ keepAlive: AnyObject, analyzer: SpectrumAnalyzer, bandsPerOctave: Int = 6) -> SpectrumSnapshot? {
        guard let rs = keepAlive as? RenderState else { return nil }
        return analyzer.analyze(ring: rs.spectrum, sampleRate: rs.sampleRate, bandsPerOctave: bandsPerOctave)
    }

    /// Arms the spectrum ring of a ``makeIOCycleBody`` body without analysing.
    @_spi(Testing)
    public static func armIOCycleSpectrum(_ keepAlive: AnyObject) {
        (keepAlive as? RenderState)?.spectrum.arm()
    }
}

// MARK: - Test hook

extension CorrectionEngine {
    /// Runs the exact IOProc body once on caller-built buffers (no Core Audio I/O): tap channels are read from
    /// `input` starting at `tapFirstChannel`, rendered through `renderer`, and written to `outputChannels` of
    /// `output`. Lets tests verify channel mapping without the System Audio Recording permission.
    @_spi(Testing)
    public static func simulateIOCycle(renderer: EQRenderer, outputChannels: [Int], sampleRate: Double,
                                       input: UnsafePointer<AudioBufferList>, output: UnsafeMutablePointer<AudioBufferList>,
                                       frameCount: Int, tapFirstChannel: Int, tapChannelCount: Int,
                                       inputSampleTime: Double = 0, outputSampleTime: Double = 0,
                                       pre: RenderInsert? = nil, post: RenderInsert? = nil,
                                       maxFrames: Int? = nil,
                                       additionalPairs: [(renderer: EQRenderer, channels: [Int])] = [],
                                       pairInputs: [PairInput] = [],
                                       tapStreamFirstChannel: Int? = nil,
                                       subwooferChannels: [Int] = []) -> Status {
        let map = tapStreamFirstChannel.map { RenderState.TapMap(firstDeviceChannel: $0, channelCount: tapChannelCount) }
        let rs = RenderState(renderer: renderer, outputChannels: outputChannels, subwooferChannels: subwooferChannels,
                             sampleRate: sampleRate,
                             tapChannels: map == nil ? tapChannelCount : outputChannels.count,
                             maxFrames: maxFrames ?? RenderState.defaultMaxFrames,
                             inserts: InsertPairRT(pre: pre, post: post), lanes: testLanes(additionalPairs, inputs: pairInputs),
                             tapMap: map)
        rs.setInsertLatency(pre: pre, post: post)
        rs.renderCycle(TapIO(input: input, output: output, frameCount: frameCount, tapFirstChannel: tapFirstChannel,
                             tapChannelCount: tapChannelCount, inputSampleTime: inputSampleTime,
                             outputSampleTime: outputSampleTime, hostTime: 0))
        var s = Status.initial
        s.pairs = additionalPairs.map { PairStatus(channels: $0.channels, enabled: true) }
        rs.merge(into: &s)
        withExtendedLifetime((pre?.owner, post?.owner)) {}
        return s
    }

    static func testLanes(_ pairs: [(renderer: EQRenderer, channels: [Int])], inputs: [PairInput] = []) -> [RenderState.Lane] {
        pairs.enumerated().compactMap { i, p in
            ChannelPair(channels: p.channels).map {
                RenderState.Lane(renderer: p.renderer, pair: $0, enabled: true,
                                 ownInput: (i < inputs.count ? inputs[i] : .ownChannels) == .ownChannels)
            }
        }
    }

    /// Sets the input of additional pair `index` of a ``makeIOCycleBody`` body (T49; takes effect on the next cycle).
    @_spi(Testing)
    public static func setIOCyclePairInput(_ keepAlive: AnyObject, index: Int, input: PairInput) {
        guard let rs = keepAlive as? RenderState, index >= 0, index < rs.laneCount else { return }
        let target = rs.lanePairs[index]
        rs.setLaneInputs { $0 == target ? input == .ownChannels : rs.laneOwnInput($0) }
    }

    /// Device channels a ``makeIOCycleBody`` body passes through unchanged (T49, device-stream tap map).
    @_spi(Testing)
    public static func ioCyclePassthroughChannels(_ keepAlive: AnyObject) -> [Int] {
        (keepAlive as? RenderState)?.passthroughChannels ?? []
    }

    /// Sets the enable target of additional pair `index` of a ``makeIOCycleBody`` body (the IO side fades to it).
    @_spi(Testing)
    public static func setIOCyclePairEnabled(_ keepAlive: AnyObject, index: Int, enabled: Bool) {
        guard let rs = keepAlive as? RenderState, index >= 0, index < rs.laneCount else { return }
        let target = rs.lanePairs[index]
        rs.setLaneTargets { $0 == target ? enabled : (rs.laneTargetIsOn($0)) }
    }
}

extension CorrectionEngine {
    /// The IOProc body as a reusable closure (for realtime-safety probes in tests). The returned object keeps
    /// the render state alive.
    @_spi(Testing)
    public static func makeIOCycleBody(renderer: EQRenderer, outputChannels: [Int], sampleRate: Double,
                                       tapFirstChannel: Int, tapChannelCount: Int,
                                       pre: RenderInsert? = nil, post: RenderInsert? = nil,
                                       additionalPairs: [(renderer: EQRenderer, channels: [Int])] = [],
                                       pairInputs: [PairInput] = [],
                                       tapStreamFirstChannel: Int? = nil,
                                       subwooferChannels: [Int] = [])
        -> (keepAlive: AnyObject, body: (UnsafePointer<AudioBufferList>, UnsafeMutablePointer<AudioBufferList>, Int) -> Void) {
        let map = tapStreamFirstChannel.map { RenderState.TapMap(firstDeviceChannel: $0, channelCount: tapChannelCount) }
        let rs = RenderState(renderer: renderer, outputChannels: outputChannels, subwooferChannels: subwooferChannels,
                             sampleRate: sampleRate,
                             tapChannels: map == nil ? tapChannelCount : outputChannels.count,
                             inserts: InsertPairRT(pre: pre, post: post),
                             lanes: testLanes(additionalPairs, inputs: pairInputs), tapMap: map)
        rs.activeOwners = [pre?.owner, post?.owner].compactMap { $0 }
        rs.setInsertLatency(pre: pre, post: post)
        let block = rs.makeBlock()
        return (rs, { input, output, frames in
            block(TapIO(input: input, output: output, frameCount: frames, tapFirstChannel: tapFirstChannel,
                        tapChannelCount: tapChannelCount, inputSampleTime: 0, outputSampleTime: 0, hostTime: 0))
        })
    }
}

extension CorrectionEngine {
    /// Posts a new insert pair to the render state of a ``makeIOCycleBody(renderer:outputChannels:sampleRate:tapFirstChannel:tapChannelCount:pre:post:)``
    /// body, exactly as ``setInserts(pre:post:)`` does for a running stream (the body adopts it on its next cycle).
    /// The caller keeps the inserts' owners alive. Returns the posted generation.
    @_spi(Testing)
    @discardableResult
    public static func postIOCycleInserts(_ keepAlive: AnyObject, pre: RenderInsert?, post: RenderInsert?) -> Int {
        guard let rs = keepAlive as? RenderState else { return 0 }
        rs.setInsertLatency(pre: pre, post: post)
        return rs.mailbox.post(InsertPairRT(pre: pre, post: post))
    }

    /// Generation the body's IO side has adopted (see ``postIOCycleInserts(_:pre:post:)``).
    @_spi(Testing)
    public static func adoptedIOCycleInsertGeneration(_ keepAlive: AnyObject) -> Int {
        (keepAlive as? RenderState)?.mailbox.adoptedGeneration.pointee ?? 0
    }

    /// T75: loudness of a ``makeIOCycleBody`` body's output, integrated by `meter` (drains the body's ring; pass the
    /// same meter every time).
    @_spi(Testing)
    public static func ioCycleLoudness(_ keepAlive: AnyObject, meter: LoudnessMeter,
                                       key: LoudnessMeter.ProgrammeKey? = nil) -> OutputLoudness? {
        guard let rs = keepAlive as? RenderState else { return nil }
        return meter.update(from: rs.loudness, key: key)
    }

    /// Counters, latency and meter of a ``makeIOCycleBody(renderer:outputChannels:sampleRate:tapFirstChannel:tapChannelCount:pre:post:)`` body.
    @_spi(Testing)
    public static func ioCycleStatus(_ keepAlive: AnyObject) -> Status {
        var s = Status.initial
        (keepAlive as? RenderState)?.merge(into: &s)
        return s
    }
}

extension CorrectionEngine {
    /// The `SystemAudioTap.Options` the engine builds for `source` (no tap is created).
    @_spi(Testing)
    public static func tapOptionsForTesting(_ source: TapSource, outputDeviceUID: String, stream: Int = 0) throws -> SystemAudioTap.Options {
        try tapOptions(for: source, outputDeviceUID: outputDeviceUID, stream: stream)
    }

    /// Notes ``Status/pairProblems`` gets for `settings` while a tap of `kind` on `stream` runs (T49).
    @_spi(Testing)
    public static func pairTapNotesForTesting(_ settings: [PairSetting], kind: TapKind, stream: AudioDeviceStreamChannels?,
                                              primary: [Int]) -> [String] {
        pairTapNotes(settings, tap: TapAttempt(source: .global(mute: .unmuted), kind: kind, stream: stream), primary: primary)
    }
}
