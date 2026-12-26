import Accelerate
import Foundation
import RTCore
import RTProfile
import os

/// One channel of audio in caller-owned memory: `base[i * stride]` is frame `i`.
///
/// Used by ``EQRenderer/process(inputs:inputCount:outputs:outputCount:frameCount:)`` so the renderer can
/// read interleaved Core Audio buffers (stride = channels per buffer) or planar arrays (stride 1) without copies.
public struct EQChannelPointer {
    public var base: UnsafeMutablePointer<Float>
    public var stride: Int
    public init(base: UnsafeMutablePointer<Float>, stride: Int = 1) {
        self.base = base
        self.stride = stride
    }
}

/// Realtime-safe EQ core, independent of Core Audio.
///
/// Signal flow per output channel `c`:
///
///     input → [channel map] → dry ─┬─────────────────────────────────────────────┐
///                                  └→ biquad cascade(c) × preamp(c) → (crossfade  │
///                                     from previous program while swapping) →     │
///                                     linked safety limiter / clip guard → wet ─→ bypass mix → output
///
/// * **Programs.** A program is a complete coefficient set (per-channel cascades, preamps, limiter settings)
///   computed for one sample rate on the *control* side (``setEQ(_:profileID:immediate:)``,
///   ``setSampleRate(_:)``). It is written into one of four preallocated slots and handed to the audio
///   thread through a mailbox. The audio thread only ever *try*-locks the mailbox (`os_unfair_lock_trylock`,
///   which never blocks); if the control side happens to hold it, the audio thread keeps the current program
///   and retries on the next slice. No allocation, no blocking lock, no ObjC and no Swift ARC traffic happen
///   in ``process(inputs:inputCount:outputs:outputCount:frameCount:)`` (verified in `RealtimeSafetyTests`).
/// * **Glitch-free swaps.** A newly accepted program starts with the previous program's filter state
///   (warm start), and old and new cascades run in parallel for ``Configuration/transitionSeconds`` with a
///   linear crossfade. Bypass toggles ramp the dry/wet mix over the same time.
/// * **Bypass is level-matched by default** (T31, ``BypassMode/levelMatched``): the dry path gets a plain gain
///   equal to the active program's level change (mean magnitude of preamp + filters over 200 Hz–2 kHz, computed
///   on the control side when the program is built; the preamp alone if that can't be computed; never above
///   0 dB), so on/off compare at equal loudness. The gain ramps over the bypass ramp time when it changes.
///   With ``BypassMode/bitTransparent`` bypass is bit-transparent once the ramp has finished: output = input
///   exactly (the limiter is part of the wet path). A flat program has 0 dB gain, so matched bypass of a flat
///   program is bit-transparent too.
/// * **Limiter.** Linked across channels, instant attack (gain is computed from a peak envelope that includes
///   the current sample, so the output can never exceed the threshold), exponential release. Below the
///   threshold the gain is exactly 1, i.e. bit-transparent. Non-finite samples are zeroed and the filter
///   state is reset (counted in ``Statistics/nonFiniteResets``).
/// * **Per-channel alignment (T43).** Each program also carries a per-channel delay (whole samples, read from a
///   preallocated input history ring sized for ``Configuration/maxDelaySeconds`` at
///   ``Configuration/maxDelaySampleRate``), a level gain and a polarity sign folded into the preamp. Alignment changes
///   are program swaps, so they crossfade like any EQ change. In level-matched bypass the dry path keeps the delay and
///   polarity and gets the level trim inside its matched gain (A/B compares tone, not an image shift); bit-transparent
///   bypass outputs the raw input. A neutral alignment is an exact no-op.
/// * **Bass management (SB3).** A program can also carry main speakers plus subwoofers
///   (``setEQ(channels:alignment:phase:bassManagement:mainChannels:profileID:immediate:)``): every channel then has an explicit
///   source (an input, or the mean of inputs 0 and 1 for a sub) and a system stage (crossover sections) between the
///   delay and the EQ. The system stage, every channel's delay and polarity and the sub levels form the dry path too,
///   so both bypass modes keep the speaker system and remove only the EQs; the limiter then acts on the output after
///   the bypass mix. A program without subwoofers is exactly the pre-SB3 program.
/// * **Phase correction (T82, opt-in).** Only a renderer created with ``Configuration/maxPhaseTaps`` > 0 has the
///   path, and only a program built from a profile with an active `PhaseCorrection` uses it: the cascade's input is
///   then the input history convolved with a per-channel all-pass FIR (`vDSP_conv`, taps designed on the control side
///   for the running rate), and every channel's dry path is delayed by the correction's latency. Without it the code
///   path and the arithmetic are the ones described above, bit for bit. Phase changes are program swaps (crossfaded).
///   Level-matched bypass keeps the latency (no time jump on A/B), bit-transparent bypass outputs the raw input.
///   A bass-managed program (SB3) does not apply phase correction (the fit was made without the crossover); the
///   reason is reported in ``phaseCorrectionSkippedReason``.
/// * **Latency.** The largest channel delay of the current program plus the phase correction's latency (0 without
///   either: IIR, no look-ahead).
///
/// Threading: control methods may be called from any thread (serialised internally). `process` must be
/// called from one thread at a time (the audio thread).
public final class EQRenderer: @unchecked Sendable {

    // MARK: Public types

    /// Fixed capacities and DSP options. Memory for all of it is allocated in `init`.
    public struct Configuration: Sendable, Equatable {
        /// Maximum number of channels processed (extra output channels are left untouched).
        public var maxChannels: Int
        /// Maximum biquad sections per channel. ``setEQ(_:profileID:immediate:)`` throws beyond this.
        public var maxSections: Int
        /// Internal slice length; longer callbacks are processed in several slices (any length works).
        public var maxFramesPerSlice: Int
        /// Crossfade time for program swaps and the bypass ramp. 0 = instant (clicks; for tests).
        public var transitionSeconds: Double
        /// Safety limiter after the EQ.
        public var limiter: LimiterSettings
        /// Initial bypass mode (change later with ``setBypassMode(_:)``).
        public var bypassMode: BypassMode
        /// Longest per-channel delay (T43), seconds. With ``maxDelaySampleRate`` it sizes the preallocated delay
        /// line; longer requested delays are clamped.
        public var maxDelaySeconds: Double
        /// Highest sample rate at which ``maxDelaySeconds`` is still available (above it the delay is clamped to the
        /// line's length).
        public var maxDelaySampleRate: Double
        /// Longest phase-correction FIR (T82), taps. 0 (the default) = this renderer has no phase-correction path at
        /// all: a profile's phase correction is ignored and nothing is allocated for it. The correction engine asks
        /// for ``enginePhaseTaps``; sidetone, passthrough and other users keep 0.
        public var maxPhaseTaps: Int

        /// Capacity the correction engine uses: 20 ms of latency at 96 kHz (2 · 1920 + 1 taps).
        public static let enginePhaseTaps = 4096

        public init(maxChannels: Int = 8, maxSections: Int = 32, maxFramesPerSlice: Int = 1024,
                    transitionSeconds: Double = 0.02, limiter: LimiterSettings = LimiterSettings(),
                    bypassMode: BypassMode = .levelMatched, maxDelaySeconds: Double = 0.010,
                    maxDelaySampleRate: Double = 384_000, maxPhaseTaps: Int = 0) {
            self.maxChannels = maxChannels
            self.maxSections = maxSections
            self.maxFramesPerSlice = maxFramesPerSlice
            self.transitionSeconds = transitionSeconds
            self.limiter = limiter
            self.bypassMode = bypassMode
            self.maxDelaySeconds = maxDelaySeconds
            self.maxDelaySampleRate = maxDelaySampleRate
            self.maxPhaseTaps = max(0, maxPhaseTaps)
        }
    }

    /// What bypass sounds like (T31).
    public enum BypassMode: String, Sendable, Equatable, CaseIterable, Codable {
        /// Dry signal × the active program's level change (≤ 0 dB), so A/B compares at equal loudness. Default.
        case levelMatched
        /// Output = input exactly once the ramp has finished.
        case bitTransparent
    }

    /// Safety limiter settings.
    public struct LimiterSettings: Sendable, Equatable {
        /// When false the wet path is only guarded against NaN/Inf.
        public var enabled: Bool
        /// Ceiling in dBFS; the wet output never exceeds it. Below it the limiter is bit-transparent.
        public var thresholdDB: Double
        /// Time for the gain to recover by 1/e after a peak.
        public var releaseSeconds: Double

        public init(enabled: Bool = true, thresholdDB: Double = -0.3, releaseSeconds: Double = 0.15) {
            self.enabled = enabled
            self.thresholdDB = thresholdDB
            self.releaseSeconds = releaseSeconds
        }
    }

    /// Counters written by the audio thread (word-sized stores; read without synchronisation, so a value may
    /// be one slice stale).
    public struct Statistics: Sendable, Equatable {
        /// Frames processed since init.
        public var renderedFrames: Int
        /// Programs accepted by the audio thread (swaps, sample-rate rebuilds, resets).
        public var programSwaps: Int
        /// Frames in which the limiter reduced gain.
        public var limitedFrames: Int
        /// Lowest limiter gain seen since ``resetStatistics()`` (dB, 0 = never engaged).
        public var minLimiterGainDB: Double
        /// Times a non-finite sample forced a state reset.
        public var nonFiniteResets: Int
        /// A posted program has not been picked up yet (no audio running, or a crossfade is in progress).
        public var programPending: Bool
        /// A crossfade is currently running.
        public var crossfading: Bool
    }

    /// Errors from the control API.
    public enum ConfigurationError: Error, Equatable, CustomStringConvertible {
        case tooManySections(channel: Int, count: Int, max: Int)
        case invalidFilter(channel: Int, index: Int, reason: String)
        case invalidSampleRate(Double)
        /// SB3: main speakers + subwoofers need more channels than the renderer holds.
        case tooManyChannels(count: Int, max: Int)

        public var description: String {
            switch self {
            case let .tooManyChannels(n, m): return "\(n) channels (main speakers and subwoofers); the renderer holds at most \(m)"
            case let .tooManySections(c, n, m): return "Channel \(c) has \(n) enabled filters; the renderer holds at most \(m)"
            case let .invalidFilter(c, i, r): return "Channel \(c) filter \(i) is invalid: \(r)"
            case let .invalidSampleRate(r): return "Invalid sample rate \(r)"
            }
        }
    }

    // MARK: Raw storage (shared with the audio thread; no ARC, no exclusivity checks)

    struct Slot {
        var coeffs: UnsafeMutablePointer<Double>   // [channel][section][b0 b1 b2 a1 a2]
        var sections: UnsafeMutablePointer<Int>    // [channel]
        var gain: UnsafeMutablePointer<Float>      // [channel] linear preamp × level trim × polarity sign
        var bypassGain: UnsafeMutablePointer<Float> // [channel] signed linear level-matched bypass gain (|g| ≤ 1)
        var delay: UnsafeMutablePointer<Int>       // [channel] dry delay in samples: channel delay (T43) + phaseLatency
        var fir: UnsafeMutablePointer<Float>       // [min(channel, 1)][maxPhaseTaps] time-reversed all-pass taps (T82)
        var firLen: Int                            // taps in use; 0 = no phase correction (the default path)
        var phaseLatency: Int                      // samples; part of every `delay` entry
        var state: UnsafeMutablePointer<Double>    // [channel][section][z1 z2]
        var programChannels: Int                   // channel c uses program min(c, programChannels-1)
        var fadeFrames: Int                        // program crossfade (0 = immediate)
        var rampFrames: Int                        // bypass ramp
        var limiterEnabled: Bool
        var threshold: Float
        var releaseCoef: Float
        var resetOnAccept: Bool
        // SB3 bass management (all neutral for a program without subwoofers).
        var source: UnsafeMutablePointer<Int>      // [channel] input: −2 legacy map, −1 mean of inputs 0 and 1, k = input k
        var xcoeffs: UnsafeMutablePointer<Double>  // [channel][system section][b0 b1 b2 a1 a2] crossover, before the EQ
        var xsections: UnsafeMutablePointer<Int>   // [channel]
        var xstate: UnsafeMutablePointer<Double>   // [channel][system section][z1 z2]
        var trimGain: UnsafeMutablePointer<Float>  // [channel] signed linear trim the dry path keeps in bit-transparent mode
        var bassManaged: Bool                      // dry path always aligned + crossed over; limiter on the output
    }

    struct Mailbox {
        var pending: Int = -1
        var current: Int = 0
        var previous: Int = -1
        var bypass: Bool = false
        var matched: Bool = true
    }

    struct RTState {
        var current: Int = 0
        var previous: Int = -1
        var fadePos: Int = 0
        var fadeLen: Int = 0
        var bypassMix: Float = 0       // 0 = wet, 1 = dry
        var bypassTarget: Float = 0
        var matched: Bool = true
        var env: Float = 0
        var renderedFrames: Int = 0
        var swaps: Int = 0
        var limitedFrames: Int = 0
        var minGain: Float = 1
        var nonFinite: Int = 0
        var writePos: Int = 0          // delay-line write index (masked)
    }

    static let slotCount = 4
    /// Most crossover sections per channel (SB3; LR8 = 4).
    static let maxSystemSections = 4

    /// The configuration the renderer was created with.
    public let configuration: Configuration

    private let maxCh: Int
    private let maxSec: Int
    private let maxFrames: Int
    private let slots: UnsafeMutablePointer<Slot>
    private let lock: UnsafeMutablePointer<os_unfair_lock>
    private let mailbox: UnsafeMutablePointer<Mailbox>
    private let rt: UnsafeMutablePointer<RTState>
    private let dry: UnsafeMutablePointer<Float>   // [channel][frame]
    private let wet: UnsafeMutablePointer<Float>
    private let old: UnsafeMutablePointer<Float>
    private let work: UnsafeMutablePointer<SIMD2<Double>> // [frame], one lane per channel of a pair
    private let dryGain: UnsafeMutablePointer<Float> // [channel] current (ramping) bypass gain, audio thread only
    // T43 delay line: input history per channel (power-of-two ring), delayed-read scratch, dry-alignment ramp.
    private let ring: UnsafeMutablePointer<Float>    // [channel][ringLen]
    private let ringLen: Int
    private let ringMask: Int
    /// Longest delay (samples) the ring holds.
    private let maxDelaySamples: Int
    private let delA: UnsafeMutablePointer<Float>    // [channel][frame] current program's delayed input / aligned dry
    private let delB: UnsafeMutablePointer<Float>    // [channel][frame] previous program's delayed input
    private let alignMix: UnsafeMutablePointer<Float> // [channel] 0 = raw dry, 1 = aligned dry (audio thread only)
    // T82 phase correction (all empty-sized when maxPhaseTaps == 0).
    private let maxTaps: Int
    private let firChannels: Int                     // tap sets per slot (left, right)
    private let firIn: UnsafeMutablePointer<Float>   // [maxTaps + frame] contiguous copy of the input history
    private let firA: UnsafeMutablePointer<Float>    // [channel][frame] current program's phase-corrected input
    private let firB: UnsafeMutablePointer<Float>    // [channel][frame] previous program's phase-corrected input

    // Control-side state (guarded by `control`; never touched by the audio thread).
    private let control = NSLock()
    private var channelEQ: [EQSettings] = []
    private var profile: UUID?
    private var rate: Double
    private var bypassed = false
    private var mode: BypassMode
    private var levelDB: [Double] = [0]
    private var alignmentSetting: ChannelAlignment = .none
    private var delaySamples: [Int] = [0]
    private var bassSetting: BassManagement?
    private var mainCount = 2
    private var phaseSetting: PhaseCorrection?
    private var phaseFrames = 0
    private var phaseSkipped: String?

    // MARK: Init

    /// - Parameters:
    ///   - configuration: capacities and DSP options.
    ///   - sampleRate: initial rate; change later with ``setSampleRate(_:)``.
    public init(configuration: Configuration = Configuration(), sampleRate: Double = 48_000) {
        precondition(configuration.maxChannels >= 1 && configuration.maxSections >= 1 && configuration.maxFramesPerSlice >= 16)
        precondition(sampleRate > 0 && sampleRate.isFinite)
        self.configuration = configuration
        maxCh = configuration.maxChannels
        maxSec = configuration.maxSections
        maxFrames = configuration.maxFramesPerSlice
        maxTaps = configuration.maxPhaseTaps
        firChannels = min(configuration.maxChannels, 2)
        rate = sampleRate
        mode = configuration.bypassMode
        slots = .allocate(capacity: Self.slotCount)
        for i in 0..<Self.slotCount {
            let c = UnsafeMutablePointer<Double>.allocate(capacity: maxCh * maxSec * 5)
            c.initialize(repeating: 0, count: maxCh * maxSec * 5)
            let s = UnsafeMutablePointer<Int>.allocate(capacity: maxCh)
            s.initialize(repeating: 0, count: maxCh)
            let g = UnsafeMutablePointer<Float>.allocate(capacity: maxCh)
            g.initialize(repeating: 1, count: maxCh)
            let bg = UnsafeMutablePointer<Float>.allocate(capacity: maxCh)
            bg.initialize(repeating: 1, count: maxCh)
            let st = UnsafeMutablePointer<Double>.allocate(capacity: maxCh * maxSec * 2)
            st.initialize(repeating: 0, count: maxCh * maxSec * 2)
            let dl = UnsafeMutablePointer<Int>.allocate(capacity: maxCh)
            dl.initialize(repeating: 0, count: maxCh)
            let src = UnsafeMutablePointer<Int>.allocate(capacity: maxCh)
            src.initialize(repeating: -2, count: maxCh)
            let xc = UnsafeMutablePointer<Double>.allocate(capacity: maxCh * Self.maxSystemSections * 5)
            xc.initialize(repeating: 0, count: maxCh * Self.maxSystemSections * 5)
            let xs = UnsafeMutablePointer<Int>.allocate(capacity: maxCh)
            xs.initialize(repeating: 0, count: maxCh)
            let xst = UnsafeMutablePointer<Double>.allocate(capacity: maxCh * Self.maxSystemSections * 2)
            xst.initialize(repeating: 0, count: maxCh * Self.maxSystemSections * 2)
            let tg = UnsafeMutablePointer<Float>.allocate(capacity: maxCh)
            tg.initialize(repeating: 1, count: maxCh)
            let fr = UnsafeMutablePointer<Float>.allocate(capacity: max(1, firChannels * maxTaps))
            fr.initialize(repeating: 0, count: max(1, firChannels * maxTaps))
            (slots + i).initialize(to: Slot(coeffs: c, sections: s, gain: g, bypassGain: bg, delay: dl, fir: fr, firLen: 0,
                                            phaseLatency: 0, state: st, programChannels: 1,
                                            fadeFrames: 0, rampFrames: 0, limiterEnabled: false, threshold: 1, releaseCoef: 0,
                                            resetOnAccept: false, source: src, xcoeffs: xc, xsections: xs, xstate: xst,
                                            trimGain: tg, bassManaged: false))
        }
        lock = .allocate(capacity: 1)
        lock.initialize(to: os_unfair_lock())
        mailbox = .allocate(capacity: 1)
        mailbox.initialize(to: Mailbox(matched: configuration.bypassMode == .levelMatched))
        rt = .allocate(capacity: 1)
        rt.initialize(to: RTState(matched: configuration.bypassMode == .levelMatched))
        dryGain = .allocate(capacity: maxCh); dryGain.initialize(repeating: 1, count: maxCh)
        dry = .allocate(capacity: maxCh * maxFrames); dry.initialize(repeating: 0, count: maxCh * maxFrames)
        wet = .allocate(capacity: maxCh * maxFrames); wet.initialize(repeating: 0, count: maxCh * maxFrames)
        old = .allocate(capacity: maxCh * maxFrames); old.initialize(repeating: 0, count: maxCh * maxFrames)
        work = .allocate(capacity: maxFrames); work.initialize(repeating: .zero, count: maxFrames)
        let wantDelay = configuration.maxDelaySeconds * configuration.maxDelaySampleRate
        maxDelaySamples = wantDelay.isFinite && wantDelay > 0 ? Int(wantDelay.rounded(.up)) : 0
        var len = 1
        while len < maxDelaySamples + maxTaps + maxFrames { len <<= 1 }   // maxTaps == 0: the pre-T82 length
        ringLen = len
        ringMask = len - 1
        ring = .allocate(capacity: maxCh * len); ring.initialize(repeating: 0, count: maxCh * len)
        delA = .allocate(capacity: maxCh * maxFrames); delA.initialize(repeating: 0, count: maxCh * maxFrames)
        delB = .allocate(capacity: maxCh * maxFrames); delB.initialize(repeating: 0, count: maxCh * maxFrames)
        alignMix = .allocate(capacity: maxCh)
        alignMix.initialize(repeating: configuration.bypassMode == .levelMatched ? 1 : 0, count: maxCh)
        let firScratch = maxTaps > 0 ? maxCh * maxFrames : 1
        firIn = .allocate(capacity: maxTaps + maxFrames); firIn.initialize(repeating: 0, count: maxTaps + maxFrames)
        firA = .allocate(capacity: firScratch); firA.initialize(repeating: 0, count: firScratch)
        firB = .allocate(capacity: firScratch); firB.initialize(repeating: 0, count: firScratch)
        // Slot 0 = flat program, active from the start.
        write(program: Self.compile(channelEQ: [], alignment: .none, phase: nil, bass: nil, mainChannels: 2, sampleRate: rate,
                                    maxDelay: maxDelaySamples, maxPhaseTaps: maxTaps), into: 0, reset: true)
    }

    deinit {
        for i in 0..<Self.slotCount {
            let s = slots[i]
            s.coeffs.deallocate(); s.sections.deallocate(); s.gain.deallocate(); s.bypassGain.deallocate(); s.state.deallocate()
            s.delay.deallocate(); s.fir.deallocate()
            s.source.deallocate(); s.xcoeffs.deallocate(); s.xsections.deallocate(); s.xstate.deallocate(); s.trimGain.deallocate()
        }
        slots.deallocate()
        lock.deallocate()
        mailbox.deallocate()
        rt.deallocate()
        dryGain.deallocate()
        dry.deallocate(); wet.deallocate(); old.deallocate(); work.deallocate()
        ring.deallocate(); delA.deallocate(); delB.deallocate(); alignMix.deallocate()
        firIn.deallocate(); firA.deallocate(); firB.deallocate()
    }

    // MARK: Control API (any thread, not realtime)

    /// Sample rate the current program was computed for.
    public var sampleRate: Double { control.withLock { rate } }
    /// Requested bypass state (the audio thread ramps towards it).
    public var isBypassed: Bool { control.withLock { bypassed } }
    /// Profile id passed with the last ``setEQ(_:profileID:immediate:)``.
    public var activeProfileID: UUID? { control.withLock { profile } }
    /// Per-channel EQ currently requested (empty = flat).
    public var channelSettings: [EQSettings] { control.withLock { channelEQ } }
    /// Added latency of this stage in frames: the largest per-channel delay of the requested program (T43) plus the
    /// phase correction's latency (T82); 0 without either (IIR filters, no look-ahead limiter).
    public var latencyFrames: Int { control.withLock { delaySamples.max() ?? 0 } }
    /// The part of ``latencyFrames`` the phase correction adds (T82); 0 when it is off or not applied.
    public var phaseLatencyFrames: Int { control.withLock { phaseFrames } }
    /// Phase correction requested (T82; nil = none).
    public var phaseCorrection: PhaseCorrection? { control.withLock { phaseSetting } }
    /// Why a requested phase correction is not being applied (nil when none is requested or it is applied): this
    /// renderer has no phase path, the rate is above `PhaseCorrection.maxSampleRate`, the filter is too long, or the
    /// program is bass-managed (SB3).
    public var phaseCorrectionSkippedReason: String? { control.withLock { phaseSkipped } }
    /// Per-channel alignment currently requested (T43).
    public var alignment: ChannelAlignment { control.withLock { alignmentSetting } }
    /// Per-channel dry delay in samples at the current rate (channel `c` uses entry `min(c, count - 1)`): the
    /// alignment delay plus ``phaseLatencyFrames``.
    public var channelDelaySamples: [Int] { control.withLock { delaySamples } }
    /// Longest delay the preallocated delay line holds, samples.
    public var delayCapacitySamples: Int { maxDelaySamples }

    /// Apply a stereo EQ (left → channel 0, right → channel 1 and any further channels). `nil` = flat.
    /// - Parameters:
    ///   - alignment: per-channel level, delay and polarity (T43; left → channel 0, right → channel 1 and beyond).
    ///   - phase: opt-in phase correction (T82; nil = none). Ignored by a renderer without a phase path.
    ///   - immediate: switch without crossfade (state is still warm-started). Use for offline work.
    public func setEQ(_ eq: StereoEQ?, alignment: ChannelAlignment = .none, phase: PhaseCorrection? = nil,
                      profileID: UUID? = nil, immediate: Bool = false) throws {
        try setEQ(channels: Self.channels(eq), alignment: alignment, phase: phase, profileID: profileID, immediate: immediate)
    }

    /// Apply a profile's effective EQ (`Profile.stereoEQ`, honouring per-channel overrides), its alignment
    /// (`Profile.alignment`, T43) and its phase correction when it has an active one (`Profile.activePhaseCorrection`,
    /// T82). `nil` = flat.
    ///
    /// SB3: the profile's own `bassManagement` is **not** used unless passed as `bassManagement` (the caller knows
    /// which subwoofer channels it actually renders; see ``setEQ(channels:alignment:phase:bassManagement:mainChannels:profileID:immediate:)``).
    public func setProfile(_ profile: Profile?, bassManagement: BassManagement? = nil, mainChannels: Int = 2,
                           immediate: Bool = false) throws {
        try setEQ(channels: Self.channels(profile?.stereoEQ), alignment: profile?.alignment ?? .none,
                  phase: profile?.activePhaseCorrection, bassManagement: bassManagement, mainChannels: mainChannels, profileID: profile?.id, immediate: immediate)
    }

    private static func channels(_ eq: StereoEQ?) -> [EQSettings] {
        guard let eq else { return [] }
        return eq.isLinked ? [eq.left] : [eq.left, eq.right]
    }

    /// Apply per-channel EQs: channel `c` uses `channels[min(c, count - 1)]`; empty = flat. `alignment` (T43): left
    /// applies to channel 0, right to channel 1 and any further channels.
    ///
    /// SB3 bass management: with an active `bassManagement`, output channels `0..<mainChannels` are the main speakers
    /// (EQ from `channels`, alignment as above, high-passed when ``BassManagement/highPassMains``) and the next
    /// `bassManagement.subwoofers.count` output channels are its subwoofers, in order, each fed the mean of inputs 0
    /// and 1 through the crossover low-pass, its own EQ, level, delay and polarity. The crossover, the sub levels and
    /// every channel's delay and polarity are kept while bypassed (both modes; see the type overview), and the safety
    /// limiter then acts on the output, bypassed or not. Pass only the subwoofers whose channels are rendered.
    ///
    /// `phase` (T82): opt-in phase correction (nil = none), not applied to a bass-managed program.
    public func setEQ(channels: [EQSettings], alignment: ChannelAlignment = .none, phase: PhaseCorrection? = nil,
                      bassManagement: BassManagement? = nil, mainChannels: Int = 2, profileID: UUID? = nil, immediate: Bool = false) throws {
        try Self.validate(channels, maxSections: maxSec)
        let bass = bassManagement?.isActive == true ? bassManagement : nil
        if let bass {
            try Self.validate(bass.subwoofers.map(\.eq), maxSections: maxSec, firstChannel: max(1, mainChannels))
            guard max(1, mainChannels) + bass.subwoofers.count <= maxCh else {
                throw ConfigurationError.tooManyChannels(count: max(1, mainChannels) + bass.subwoofers.count, max: maxCh)
            }
        }
        control.lock(); defer { control.unlock() }
        channelEQ = channels
        alignmentSetting = alignment
        phaseSetting = (phase?.isActive ?? false) ? phase : nil
        bassSetting = bass
        mainCount = max(1, min(2, mainChannels))
        profile = profileID
        post(compileLocked(), reset: false, immediate: immediate)
    }

    /// Bass management currently requested (SB3; nil = none).
    public var bassManagement: BassManagement? { control.withLock { bassSetting } }

    /// Caller holds `control`.
    private func compileLocked() -> Program {
        Self.compile(channelEQ: channelEQ, alignment: alignmentSetting, phase: phaseSetting, bass: bassSetting,
                     mainChannels: mainCount, sampleRate: rate, maxDelay: maxDelaySamples, maxPhaseTaps: maxTaps)
    }

    /// Rebuild every coefficient for a new sample rate. The new program is installed with cleared filter
    /// state and no crossfade (a rate change always comes with a stream restart).
    public func setSampleRate(_ newRate: Double) throws {
        guard newRate > 0, newRate.isFinite else { throw ConfigurationError.invalidSampleRate(newRate) }
        control.lock(); defer { control.unlock() }
        rate = newRate
        post(compileLocked(), reset: true, immediate: true)
    }

    /// Ramp to (or away from) bypass (level-matched or bit-transparent, see ``bypassMode``).
    public func setBypass(_ on: Bool) {
        control.lock(); defer { control.unlock() }
        bypassed = on
        os_unfair_lock_lock(lock)
        mailbox.pointee.bypass = on
        os_unfair_lock_unlock(lock)
    }

    /// Current bypass mode.
    public var bypassMode: BypassMode { control.withLock { mode } }

    /// Switch between level-matched and bit-transparent bypass. While bypassed, the dry gain ramps to the new value.
    public func setBypassMode(_ newMode: BypassMode) {
        control.lock(); defer { control.unlock() }
        mode = newMode
        os_unfair_lock_lock(lock)
        mailbox.pointee.matched = newMode == .levelMatched
        os_unfair_lock_unlock(lock)
    }

    /// Level change of the current program per program channel (dB, ≤ 0): the gain level-matched bypass applies.
    /// Channel `c` uses entry `min(c, count - 1)`. `[0]` for a flat program.
    public var bypassLevelDB: [Double] { control.withLock { levelDB } }

    /// Gain bypass applies to `channel` right now (dB): the program's level change in level-matched mode, 0 otherwise.
    public func bypassGainDB(channel: Int = 0) -> Double {
        control.withLock { mode == .levelMatched ? levelDB[min(max(0, channel), levelDB.count - 1)] : 0 }
    }

    /// Level change of one channel's correction used for level-matched bypass (dB, clamped to ≤ 0): the mean
    /// magnitude (dB) of preamp + enabled filters over 200 Hz–2 kHz (1/12-octave grid). Falls back to the preamp
    /// alone when that can't be computed (non-finite result, or the band is above Nyquist). Not realtime-safe.
    public static func levelMatchDB(_ eq: EQSettings, sampleRate: Double) -> Double {
        let lo = 200.0, hi = 2_000.0
        var mean = Double.nan
        if sampleRate.isFinite, sampleRate / 2 > hi {
            let n = Int((log2(hi / lo) * 12).rounded()) + 1
            let freqs = (0..<n).map { lo * pow(hi / lo, Double($0) / Double(n - 1)) }
            let r = FilterCascade.response(filters: eq.filters, preampDB: eq.preampDB, frequencies: freqs, sampleRate: sampleRate)
            if r.magnitudeDB.count == n { mean = r.magnitudeDB.reduce(0, +) / Double(n) }
        }
        let db = mean.isFinite ? mean : eq.preampDB
        return db.isFinite ? min(0, db) : 0
    }

    /// Clear all filter state and the limiter envelope on the next slice (e.g. after a stream restart).
    public func reset() {
        control.lock(); defer { control.unlock() }
        post(compileLocked(), reset: true, immediate: true)
    }

    /// Snapshot of the audio-thread counters.
    public func statistics() -> Statistics {
        let s = rt.pointee
        os_unfair_lock_lock(lock)
        let pending = mailbox.pointee.pending >= 0
        os_unfair_lock_unlock(lock)
        return Statistics(renderedFrames: s.renderedFrames, programSwaps: s.swaps, limitedFrames: s.limitedFrames,
                          minLimiterGainDB: 20 * log10(Double(max(s.minGain, 1e-9))), nonFiniteResets: s.nonFinite,
                          programPending: pending, crossfading: s.previous >= 0)
    }

    /// Reset ``Statistics/minLimiterGainDB`` and ``Statistics/limitedFrames`` (benign race with the audio thread).
    public func resetStatistics() {
        rt.pointee.minGain = 1
        rt.pointee.limitedFrames = 0
    }

    /// Analytic response the renderer is expected to apply to `channel` (excluding the limiter). The magnitude
    /// includes the alignment's applied level (T43); the phase excludes its delay and polarity.
    ///
    /// SB3: with bass management, main channels include the crossover high-pass (when the mains are high-passed) and
    /// subwoofer channels are low-pass + sub EQ + sub level, relative to the mean of inputs 0 and 1.
    public func expectedResponse(on frequencies: [Double], channel: Int = 0) -> FrequencyResponse {
        let (eqs, r, a, bass, mains) = control.withLock { (channelEQ, rate, alignmentSetting, bassSetting, mainCount) }
        if let bass {
            if channel >= mains, !bass.subwoofers.isEmpty {
                let sub = bass.subwoofers[min(channel - mains, bass.subwoofers.count - 1)]
                return FilterCascade.response(filters: bass.subFilters + sub.eq.filters, preampDB: sub.eq.preampDB + sub.levelDB,
                                              frequencies: frequencies, sampleRate: r)
            }
            let side: AudioChannel = channel == 0 ? .left : .right
            let e = eqs.isEmpty ? EQSettings() : eqs[min(channel, eqs.count - 1)]
            return FilterCascade.response(filters: bass.mainFilters + e.filters, preampDB: e.preampDB + a.appliedLevelDB(side),
                                          frequencies: frequencies, sampleRate: r)
        }
        let lv = a.appliedLevelDB(channel == 0 ? .left : .right)
        guard !eqs.isEmpty else {
            return FrequencyResponse(frequencies: frequencies, magnitudeDB: frequencies.map { _ in lv },
                                     phaseDeg: frequencies.map { _ in 0 })
        }
        let e = eqs[min(channel, eqs.count - 1)]
        return FilterCascade.response(filters: e.filters, preampDB: e.preampDB + lv, frequencies: frequencies, sampleRate: r)
    }

    // MARK: Program compilation (control side)

    struct Program {
        var sections: [[Biquad]]
        var gains: [Float]          // preamp × applied level × polarity sign
        var levelDB: [Double]       // level-matched bypass gain, dB (≤ 0), level trim included
        var signs: [Float]          // polarity (±1)
        var delays: [Int]           // samples
        // SB3 (defaults = no bass management, the pre-SB3 program exactly).
        var sources: [Int] = []     // per channel; empty = all −2 (legacy channel map)
        var system: [[Biquad]] = [] // per channel crossover sections; empty = none
        var trims: [Float] = []     // per channel signed trim gain; empty = all 1
        var bassManaged = false
        // T82 (defaults = no phase correction).
        var firTaps: [[Float]] = [] // per program channel, time order; empty = no phase correction
        var phaseLatency = 0        // samples, included in `delays`
        var phaseSkipped: String?   // why a requested phase correction is not in this program
    }

    static func validate(_ channels: [EQSettings], maxSections: Int, firstChannel: Int = 0) throws {
        for (k, e) in channels.enumerated() {
            let c = firstChannel + k
            let enabled = e.filters.filter(\.enabled)
            guard enabled.count <= maxSections else {
                throw ConfigurationError.tooManySections(channel: c, count: enabled.count, max: maxSections)
            }
            guard e.preampDB.isFinite else { throw ConfigurationError.invalidFilter(channel: c, index: -1, reason: "preamp not finite") }
            for (i, f) in e.filters.enumerated() where f.enabled {
                guard f.frequency.isFinite, f.frequency > 0, f.q.isFinite, f.q > 0, f.gainDB.isFinite else {
                    throw ConfigurationError.invalidFilter(channel: c, index: i, reason: "frequency/Q must be > 0 and finite")
                }
            }
        }
    }

    /// Delay of `ms` in whole samples at `sampleRate` (rounded to the nearest sample), clamped to `[0, maxDelay]`.
    public static func delaySamples(ms: Double, sampleRate: Double, maxDelay: Int) -> Int {
        let v = (ms / 1000 * sampleRate).rounded()
        guard v.isFinite, v > 0 else { return 0 }
        return min(maxDelay, Int(v))
    }

    /// Whether `phase` can be part of a program at `sampleRate` in a renderer holding `maxPhaseTaps` taps; the
    /// reason when it cannot (nil = it can, or there is nothing to apply).
    static func phaseSkipReason(_ phase: PhaseCorrection?, sampleRate: Double, maxPhaseTaps: Int) -> String? {
        guard let phase, phase.isActive else { return nil }
        if maxPhaseTaps <= 0 { return "this audio path does not run phase correction" }
        if sampleRate > PhaseCorrection.maxSampleRate {
            return String(format: "phase correction is not applied above %.0f kHz (running at %.1f kHz)",
                          PhaseCorrection.maxSampleRate / 1000, sampleRate / 1000)
        }
        let d = phase.latencySamples(sampleRate: sampleRate)
        if d <= 0 { return "the phase correction's latency is below one sample" }
        if PhaseFIR.tapCount(latencySamples: d) > maxPhaseTaps {
            return String(format: "the phase correction's %.1f ms latency needs a longer filter than the engine holds", phase.latencyMS)
        }
        return nil
    }

    static func compile(channelEQ: [EQSettings], alignment: ChannelAlignment, phase requested: PhaseCorrection? = nil,
                        bass: BassManagement?, mainChannels: Int, sampleRate: Double, maxDelay: Int,
                        maxPhaseTaps: Int = 0) -> Program {
        if let bass, bass.isActive {
            var p = compileBassManaged(channelEQ: channelEQ, alignment: alignment, bass: bass, mainChannels: mainChannels,
                                       sampleRate: sampleRate, maxDelay: maxDelay)
            if requested?.isActive ?? false { p.phaseSkipped = "phase correction is not applied with subwoofers" }
            return p
        }
        let skipped = phaseSkipReason(requested, sampleRate: sampleRate, maxPhaseTaps: maxPhaseTaps)
        let phase = skipped == nil && (requested?.isActive ?? false) ? requested : nil
        if channelEQ.isEmpty && alignment.isNeutral && phase == nil {
            var p = Program(sections: [[]], gains: [1], levelDB: [0], signs: [1], delays: [0])
            p.phaseSkipped = skipped
            return p
        }
        // A non-neutral alignment needs one program channel per side even for a linked (or flat) EQ; so does a
        // phase correction with different left and right curves.
        var eqs = channelEQ.isEmpty ? [EQSettings()] : channelEQ
        if !alignment.isNeutral && alignment.left != alignment.right && eqs.count == 1 { eqs.append(eqs[0]) }
        if let phase, !phase.isLinked, eqs.count == 1 { eqs.append(eqs[0]) }
        let phaseLatency = phase?.latencySamples(sampleRate: sampleRate) ?? 0
        var taps: [[Float]] = []
        if let phase {
            let left = phase.taps(for: .left, sampleRate: sampleRate)
            let right = phase.isLinked ? left : phase.taps(for: .right, sampleRate: sampleRate)
            taps = eqs.indices.map { $0 == 0 ? left : right }
        }
        var sections: [[Biquad]] = [], gains: [Float] = [], levels: [Double] = [], signs: [Float] = [], delays: [Int] = []
        for (c, e) in eqs.enumerated() {
            let t = alignment[c == 0 ? .left : .right]
            let lv = alignment.appliedLevelDB(c == 0 ? .left : .right)
            // Exactly the pre-T43 arithmetic when the level is 0.
            let pre = lv == 0 ? e.preampDB : e.preampDB + lv
            let sign: Float = t.inverted ? -1 : 1
            sections.append(e.filters.filter(\.enabled).map { Biquad(filter: $0, sampleRate: sampleRate) })
            gains.append(Float(pow(10, pre / 20)) * sign)
            levels.append(levelMatchDB(EQSettings(preampDB: pre, filters: e.filters), sampleRate: sampleRate))
            signs.append(sign)
            delays.append(delaySamples(ms: t.delayMS, sampleRate: sampleRate, maxDelay: maxDelay) + phaseLatency)
        }
        var p = Program(sections: sections, gains: gains, levelDB: levels, signs: signs, delays: delays)
        p.firTaps = taps
        p.phaseLatency = phaseLatency
        p.phaseSkipped = skipped
        return p
    }

    /// SB3: mains (`mainChannels`, high-passed when asked) then one channel per subwoofer. Every channel is explicit
    /// (no `min(c, count − 1)` sharing), so outputs and program channels line up.
    static func compileBassManaged(channelEQ: [EQSettings], alignment: ChannelAlignment, bass: BassManagement,
                                   mainChannels: Int, sampleRate: Double, maxDelay: Int) -> Program {
        var p = Program(sections: [], gains: [], levelDB: [], signs: [], delays: [])
        p.bassManaged = true
        let mainX = bass.mainFilters.map { Biquad(filter: $0, sampleRate: sampleRate) }
        let subX = bass.subFilters.map { Biquad(filter: $0, sampleRate: sampleRate) }
        let mains = max(1, min(2, mainChannels))
        for c in 0..<mains {
            let e = channelEQ.isEmpty ? EQSettings() : channelEQ[min(c, channelEQ.count - 1)]
            let side: AudioChannel = c == 0 ? .left : .right
            let t = alignment[side]
            let lv = alignment.appliedLevelDB(side)
            let sign: Float = t.inverted ? -1 : 1
            p.sections.append(e.filters.filter(\.enabled).map { Biquad(filter: $0, sampleRate: sampleRate) })
            p.gains.append(Float(pow(10, (e.preampDB + lv) / 20)) * sign)
            p.levelDB.append(levelMatchDB(EQSettings(preampDB: e.preampDB + lv, filters: e.filters), sampleRate: sampleRate))
            p.signs.append(sign)
            p.delays.append(delaySamples(ms: t.delayMS, sampleRate: sampleRate, maxDelay: maxDelay))
            p.sources.append(mains == 1 ? -1 : c)
            p.system.append(mainX)
            p.trims.append(Float(pow(10, lv / 20)) * sign)
        }
        for sub in bass.subwoofers {
            let sign: Float = sub.inverted ? -1 : 1
            let lv = sub.levelDB
            p.sections.append(sub.eq.filters.filter(\.enabled).map { Biquad(filter: $0, sampleRate: sampleRate) })
            p.gains.append(Float(pow(10, (sub.eq.preampDB + lv) / 20)) * sign)
            p.levelDB.append(subLevelMatchDB(sub.eq, crossover: bass.crossover.frequency, sampleRate: sampleRate) + lv)
            p.signs.append(sign)
            p.delays.append(delaySamples(ms: sub.delayMS, sampleRate: sampleRate, maxDelay: maxDelay))
            p.sources.append(-1)
            p.system.append(subX)
            p.trims.append(Float(pow(10, lv / 20)) * sign)
        }
        return p
    }

    /// Level change of a subwoofer's EQ for level-matched bypass (dB, ≤ 0): its mean magnitude over the sub's band
    /// (two octaves below the crossover up to the crossover, at least 20 Hz), the preamp alone if that can't be
    /// computed. Not realtime-safe.
    public static func subLevelMatchDB(_ eq: EQSettings, crossover: Double, sampleRate: Double) -> Double {
        let hi = min(crossover, sampleRate / 2 * 0.9), lo = max(20, hi / 4)
        var mean = Double.nan
        if hi > lo, sampleRate.isFinite {
            let freqs = (0...24).map { lo * pow(hi / lo, Double($0) / 24) }
            let r = FilterCascade.response(filters: eq.filters, preampDB: eq.preampDB, frequencies: freqs, sampleRate: sampleRate)
            mean = r.magnitudeDB.reduce(0, +) / Double(freqs.count)
        }
        let db = mean.isFinite ? mean : eq.preampDB
        return db.isFinite ? min(0, db) : 0
    }

    /// Caller holds `control`.
    private func post(_ program: Program, reset: Bool, immediate: Bool) {
        levelDB = program.levelDB
        delaySamples = program.delays
        phaseFrames = program.phaseLatency
        phaseSkipped = program.phaseSkipped
        os_unfair_lock_lock(lock)
        let m = mailbox.pointee
        var free = -1
        for i in 0..<Self.slotCount where i != m.current && i != m.previous && i != m.pending { free = i; break }
        os_unfair_lock_unlock(lock)
        precondition(free >= 0, "no free program slot")   // 4 slots, at most 3 referenced
        write(program: program, into: free, reset: reset)
        if immediate { slots[free].fadeFrames = 0 }
        os_unfair_lock_lock(lock)
        mailbox.pointee.pending = free     // a not-yet-accepted older pending slot simply becomes free again
        os_unfair_lock_unlock(lock)
    }

    /// Writes a program into a slot the audio thread does not reference.
    private func write(program: Program, into index: Int, reset: Bool) {
        let s = slots + index
        let n = min(program.sections.count, maxCh)
        for c in 0..<n {
            let secs = program.sections[c]
            s.pointee.sections[c] = secs.count
            s.pointee.gain[c] = program.gains[c]
            let lv = program.levelDB[c]
            s.pointee.bypassGain[c] = (lv == 0 ? 1 : Float(pow(10, lv / 20))) * program.signs[c]
            s.pointee.delay[c] = program.delays[c]
            let base = s.pointee.coeffs + c * maxSec * 5
            for (k, b) in secs.enumerated() {
                let p = base + k * 5
                p[0] = b.b0; p[1] = b.b1; p[2] = b.b2; p[3] = b.a1; p[4] = b.a2
            }
            s.pointee.source[c] = c < program.sources.count ? program.sources[c] : -2
            s.pointee.trimGain[c] = c < program.trims.count ? program.trims[c] : 1
            let xs = c < program.system.count ? Array(program.system[c].prefix(Self.maxSystemSections)) : []
            s.pointee.xsections[c] = xs.count
            let xb = s.pointee.xcoeffs + c * Self.maxSystemSections * 5
            for (k, b) in xs.enumerated() {
                let p = xb + k * 5
                p[0] = b.b0; p[1] = b.b1; p[2] = b.b2; p[3] = b.a1; p[4] = b.a2
            }
        }
        s.pointee.bassManaged = program.bassManaged
        // T82: time-reversed taps per side (left, right); a program without phase correction has firLen 0.
        let firLen = program.firTaps.first?.count ?? 0
        if firLen > 0 && firLen <= maxTaps && program.firTaps.allSatisfy({ $0.count == firLen }) {
            for k in 0..<firChannels {
                let t = program.firTaps[min(k, program.firTaps.count - 1)]
                let dst = s.pointee.fir + k * maxTaps
                for j in 0..<firLen { dst[j] = t[firLen - 1 - j] }
            }
            s.pointee.firLen = firLen
            s.pointee.phaseLatency = program.phaseLatency
        } else {
            s.pointee.firLen = 0
            s.pointee.phaseLatency = 0
        }
        s.pointee.programChannels = max(1, n)
        let lim = configuration.limiter
        s.pointee.fadeFrames = max(0, Int((configuration.transitionSeconds * rate).rounded()))
        s.pointee.rampFrames = s.pointee.fadeFrames
        s.pointee.limiterEnabled = lim.enabled
        s.pointee.threshold = Float(min(1, pow(10, lim.thresholdDB / 20)))
        s.pointee.releaseCoef = lim.releaseSeconds > 0 ? Float(exp(-1 / (lim.releaseSeconds * rate))) : 0
        s.pointee.resetOnAccept = reset
    }

    // MARK: Realtime processing

    /// Process one callback. Realtime-safe: no allocation, no blocking, no ARC/ObjC.
    ///
    /// Output channel `o` (for `o < min(outputCount, maxChannels)`) reads input channel `min(o, inputCount - 1)`;
    /// a single output fed by ≥ 2 inputs gets `(in0 + in1) / 2`. Input and output may alias (in place).
    /// Output channels beyond `maxChannels` are not written.
    public func process(inputs: UnsafePointer<EQChannelPointer>, inputCount: Int,
                        outputs: UnsafePointer<EQChannelPointer>, outputCount: Int, frameCount: Int) {
        guard inputCount > 0, outputCount > 0, frameCount > 0 else { return }
        var done = 0
        while done < frameCount {
            let n = min(maxFrames, frameCount - done)
            slice(inputs, inputCount, outputs, outputCount, offset: done, frames: n)
            done += n
        }
    }

    @inline(__always)
    private func syncMailbox() {
        guard os_unfair_lock_trylock(lock) else { return }
        let r = rt
        let m = mailbox
        if r.pointee.previous < 0 { m.pointee.previous = -1 }
        r.pointee.bypassTarget = m.pointee.bypass ? 1 : 0
        r.pointee.matched = m.pointee.matched
        let p = m.pointee.pending
        if p >= 0 && r.pointee.previous < 0 {
            let next = slots + p
            let cur = slots + r.pointee.current
            if next.pointee.resetOnAccept {
                next.pointee.state.update(repeating: 0, count: maxCh * maxSec * 2)
                next.pointee.xstate.update(repeating: 0, count: maxCh * Self.maxSystemSections * 2)
                r.pointee.env = 0
                r.pointee.bypassMix = r.pointee.bypassTarget
                let bm = next.pointee.bassManaged
                for c in 0..<maxCh {
                    let pc = min(c, next.pointee.programChannels - 1)
                    dryGain[c] = r.pointee.matched ? next.pointee.bypassGain[pc] : next.pointee.trimGain[pc]
                    alignMix[c] = r.pointee.matched || bm ? 1 : 0
                }
                ring.update(repeating: 0, count: maxCh * ringLen)
                r.pointee.previous = -1
            } else {
                // Warm start: carry each channel's section state over where the section exists in both programs.
                for c in 0..<maxCh {
                    let nNew = next.pointee.sections[min(c, next.pointee.programChannels - 1)]
                    let nOld = cur.pointee.sections[min(c, cur.pointee.programChannels - 1)]
                    let dst = next.pointee.state + c * maxSec * 2
                    let src = cur.pointee.state + c * maxSec * 2
                    let keep = min(nNew, nOld)
                    if keep > 0 { dst.update(from: src, count: keep * 2) }
                    if nNew > keep { (dst + keep * 2).update(repeating: 0, count: (nNew - keep) * 2) }
                    // SB3 crossover sections, the same way.
                    let xNew = next.pointee.xsections[min(c, next.pointee.programChannels - 1)]
                    let xOld = cur.pointee.xsections[min(c, cur.pointee.programChannels - 1)]
                    let xd = next.pointee.xstate + c * Self.maxSystemSections * 2
                    let xsrc = cur.pointee.xstate + c * Self.maxSystemSections * 2
                    let xk = min(xNew, xOld)
                    if xk > 0 { xd.update(from: xsrc, count: xk * 2) }
                    if xNew > xk { (xd + xk * 2).update(repeating: 0, count: (xNew - xk) * 2) }
                }
                r.pointee.previous = next.pointee.fadeFrames > 0 ? r.pointee.current : -1
            }
            r.pointee.current = p
            r.pointee.fadePos = 0
            r.pointee.fadeLen = next.pointee.fadeFrames
            r.pointee.swaps &+= 1
            m.pointee.current = p
            m.pointee.previous = r.pointee.previous
            m.pointee.pending = -1
        }
        os_unfair_lock_unlock(lock)
    }

    @inline(__always)
    private static func cascade(_ coeffs: UnsafePointer<Double>, _ count: Int, _ state: UnsafeMutablePointer<Double>,
                                _ gain: Float, _ input: UnsafePointer<Float>, _ output: UnsafeMutablePointer<Float>,
                                _ work: UnsafeMutablePointer<Double>, _ frames: Int) {
        for i in 0..<frames { work[i] = Double(input[i]) }
        BiquadCascade.run(coeffs, count, state, work, stride: 1, frames: frames)
        for i in 0..<frames { output[i] = Float(work[i]) * gain }
    }

    /// Two channels' cascades in one pass (`BiquadCascade.runPair`); the same samples as two `cascade` calls. The
    /// sections one channel has beyond the other's run on their own.
    @inline(__always)
    private static func cascadePair(_ ca: UnsafePointer<Double>, _ cb: UnsafePointer<Double>, _ na: Int, _ nb: Int,
                                    _ za: UnsafeMutablePointer<Double>, _ zb: UnsafeMutablePointer<Double>,
                                    _ ga: Float, _ gb: Float, _ ina: UnsafePointer<Float>, _ inb: UnsafePointer<Float>,
                                    _ outa: UnsafeMutablePointer<Float>, _ outb: UnsafeMutablePointer<Float>,
                                    _ work: UnsafeMutablePointer<SIMD2<Double>>, _ frames: Int) {
        for i in 0..<frames { work[i] = SIMD2(Double(ina[i]), Double(inb[i])) }
        let both = min(na, nb)
        BiquadCascade.runPair(ca, cb, both, za, zb, work, frames: frames)
        let lanes = UnsafeMutableRawPointer(work).assumingMemoryBound(to: Double.self)
        if na > both { BiquadCascade.run(ca + both * 5, na - both, za + both * 2, lanes, stride: 2, frames: frames) }
        if nb > both { BiquadCascade.run(cb + both * 5, nb - both, zb + both * 2, lanes + 1, stride: 2, frames: frames) }
        for i in 0..<frames { outa[i] = Float(work[i].x) * ga; outb[i] = Float(work[i].y) * gb }
    }

    /// Copies `n` frames of a delay ring starting at `start` (masked) into contiguous `out`.
    @inline(__always)
    private func readRing(_ rb: UnsafeMutablePointer<Float>, from start: Int, into out: UnsafeMutablePointer<Float>, frames n: Int) {
        let s = start & ringMask
        let first = min(n, ringLen - s)
        out.update(from: rb + s, count: first)
        if first < n { (out + first).update(from: rb, count: n - first) }
    }

    /// T82: `out[i] = Σ_j taps[j] · in[t_i − delay − j]` for the `n` frames just written to the ring at `wp`
    /// (`reversed` holds the taps in reverse time order). Copies the needed history into contiguous scratch (the ring
    /// wraps) and runs `vDSP_conv`. Realtime-safe.
    @inline(__always)
    private func convolve(_ rb: UnsafeMutablePointer<Float>, _ wp: Int, delay: Int, reversed: UnsafePointer<Float>,
                          taps len: Int, into out: UnsafeMutablePointer<Float>, frames n: Int) {
        let total = n + len - 1
        let start = (wp - delay - (len - 1)) & ringMask
        let first = min(total, ringLen - start)
        firIn.update(from: rb + start, count: first)
        if first < total { (firIn + first).update(from: rb, count: total - first) }
        vDSP_conv(firIn, 1, reversed, 1, out, 1, vDSP_Length(n), vDSP_Length(len))
    }

    private func slice(_ inputs: UnsafePointer<EQChannelPointer>, _ inCount: Int,
                       _ outputs: UnsafePointer<EQChannelPointer>, _ outCount: Int, offset: Int, frames n: Int) {
        syncMailbox()
        let r = rt
        let chans = min(outCount, maxCh)
        let cur = slots[r.pointee.current]
        let fading = r.pointee.previous >= 0
        let prev = slots[fading ? r.pointee.previous : r.pointee.current]
        let step: Float = cur.rampFrames > 0 ? 1 / Float(cur.rampFrames) : 1
        let matched = r.pointee.matched
        let wp = r.pointee.writePos
        let mask = ringMask

        // 1. Gather dry input (channel map) into the delay line, read each program's delayed input (T43), run cascades.
        // Without a crossfade the EQ cascades of channels c and c + 1 run together, once both inputs are ready (an odd
        // last channel runs alone).
        let bassManaged = cur.bassManaged
        let scalarWork = UnsafeMutableRawPointer(work).assumingMemoryBound(to: Double.self)
        var held: UnsafeMutablePointer<Float>?
        for c in 0..<chans {
            let d = dry + c * maxFrames
            let pc = min(c, cur.programChannels - 1)
            let srcIndex = cur.source[pc]
            if srcIndex == -1 || (srcIndex == -2 && chans == 1) {
                if inCount >= 2 {
                    let a = inputs[0], b = inputs[1]
                    for i in 0..<n { d[i] = 0.5 * (a.base[(offset + i) * a.stride] + b.base[(offset + i) * b.stride]) }
                } else {
                    let a = inputs[0]
                    for i in 0..<n { d[i] = a.base[(offset + i) * a.stride] }
                }
            } else {
                let src = inputs[min(srcIndex >= 0 ? srcIndex : c, inCount - 1)]
                for i in 0..<n { d[i] = src.base[(offset + i) * src.stride] }
            }
            let rb = ring + c * ringLen
            let head = min(n, ringLen - wp)
            (rb + wp).update(from: d, count: head)
            if head < n { rb.update(from: d + head, count: n - head) }
            let dc = cur.delay[pc]
            var xc = d   // current program's input (raw when its delay is 0)
            if dc > 0 {
                xc = delA + c * maxFrames
                readRing(rb, from: wp - dc, into: xc, frames: n)
            }
            // SB3 system stage (crossover): part of the dry path too, so bypass keeps it.
            let xsc = cur.xsections[pc]
            if xsc > 0 {
                let a = delA + c * maxFrames
                Self.cascade(cur.xcoeffs + pc * Self.maxSystemSections * 5, xsc,
                             cur.xstate + c * Self.maxSystemSections * 2, 1, xc, a, scalarWork, n)
                xc = a
            }
            let w = wet + c * maxFrames
            var wetIn = xc   // the cascade's input: the delayed input, or its phase-corrected version (T82)
            if cur.firLen > 0 {
                wetIn = firA + c * maxFrames
                convolve(rb, wp, delay: dc - cur.phaseLatency, reversed: cur.fir + min(pc, firChannels - 1) * maxTaps,
                         taps: cur.firLen, into: wetIn, frames: n)
            }
            if !fading, c & 1 == 0, c + 1 < chans {
                held = wetIn
            } else if let first = held {
                held = nil
                let q = min(c - 1, cur.programChannels - 1)
                Self.cascadePair(cur.coeffs + q * maxSec * 5, cur.coeffs + pc * maxSec * 5, cur.sections[q], cur.sections[pc],
                                 cur.state + (c - 1) * maxSec * 2, cur.state + c * maxSec * 2, cur.gain[q], cur.gain[pc],
                                 first, wetIn, w - maxFrames, w, work, n)
            } else {
                Self.cascade(cur.coeffs + pc * maxSec * 5, cur.sections[pc], cur.state + c * maxSec * 2, cur.gain[pc],
                             wetIn, w, scalarWork, n)
            }
            var aligned = xc   // dry signal with the delay applied (crossfaded below while the delay changes)
            if fading {
                let pp = min(c, prev.programChannels - 1)
                let dp = prev.delay[pp]
                let xsp = prev.xsections[pp]
                let systemChange = xsc > 0 || xsp > 0
                var xp = xc
                if dp != dc || systemChange {
                    if dp == 0 { xp = d } else {
                        xp = delB + c * maxFrames
                        readRing(rb, from: wp - dp, into: xp, frames: n)
                    }
                    if xsp > 0 {
                        let b = delB + c * maxFrames
                        Self.cascade(prev.xcoeffs + pp * Self.maxSystemSections * 5, xsp,
                                     prev.xstate + c * Self.maxSystemSections * 2, 1, xp, b, scalarWork, n)
                        xp = b
                    }
                }
                let o = old + c * maxFrames
                var oldIn = xp
                if prev.firLen > 0 {
                    oldIn = firB + c * maxFrames
                    convolve(rb, wp, delay: dp - prev.phaseLatency, reversed: prev.fir + min(pp, firChannels - 1) * maxTaps,
                             taps: prev.firLen, into: oldIn, frames: n)
                }
                Self.cascade(prev.coeffs + pp * maxSec * 5, prev.sections[pp], prev.state + c * maxSec * 2, prev.gain[pp],
                             oldIn, o, scalarWork, n)
                let len = Float(max(1, r.pointee.fadeLen))
                let pos = r.pointee.fadePos
                for i in 0..<n {
                    let t = min(1, Float(pos + i + 1) / len)
                    w[i] = o[i] + (w[i] - o[i]) * t
                }
                if dp != dc || systemChange {
                    let a = delA + c * maxFrames   // xc is delA or d; element-wise in place is safe
                    for i in 0..<n {
                        let t = min(1, Float(pos + i + 1) / len)
                        a[i] = xp[i] + (xc[i] - xp[i]) * t
                    }
                    aligned = a
                }
            }
            // Dry path: aligned (delayed) in level-matched mode, raw in bit-transparent mode; ramped on a mode switch.
            // SB3: a bass-managed program's dry path is always aligned and crossed over.
            let at: Float = matched || bassManaged ? 1 : 0
            if aligned == d {
                alignMix[c] = at
            } else {
                var m = alignMix[c]
                if m == at {
                    if m >= 1 { d.update(from: aligned, count: n) }
                } else {
                    for i in 0..<n {
                        m = at > m ? min(at, m + step) : max(at, m - step)
                        d[i] = m <= 0 ? d[i] : (m >= 1 ? aligned[i] : d[i] + (aligned[i] - d[i]) * m)
                    }
                    alignMix[c] = m
                }
            }
        }
        r.pointee.writePos = (wp + n) & mask
        if fading {
            r.pointee.fadePos += n
            if r.pointee.fadePos >= r.pointee.fadeLen { r.pointee.previous = -1 }
        }

        // 2. Guard: NaN/Inf check + linked limiter on the wet path (SB3: a bass-managed program limits the output
        //    instead, after the bypass mix, see 4).
        var nonFinite = false
        if cur.limiterEnabled && !bassManaged {
            nonFinite = limit(cur, chans: chans, frames: n)
        } else {
            for c in 0..<chans {
                let w = wet + c * maxFrames
                for i in 0..<n where !w[i].isFinite { w[i] = 0; nonFinite = true }
            }
        }
        if nonFinite {
            cur.state.update(repeating: 0, count: maxCh * maxSec * 2)
            cur.xstate.update(repeating: 0, count: maxCh * Self.maxSystemSections * 2)
            if fading {
                prev.state.update(repeating: 0, count: maxCh * maxSec * 2)
                prev.xstate.update(repeating: 0, count: maxCh * Self.maxSystemSections * 2)
            }
            ring.update(repeating: 0, count: maxCh * ringLen)
            r.pointee.env = 0
            r.pointee.nonFinite &+= 1
        }

        // 3. Level-matched bypass gain on the dry path (ramped; exactly ×1 when the target is 0 dB). Signed: an
        //    inverted channel's matched gain is negative (T43), so a polarity change ramps through 0.
        for c in 0..<chans {
            let tg: Float = matched ? cur.bypassGain[min(c, cur.programChannels - 1)] : cur.trimGain[min(c, cur.programChannels - 1)]
            var g = dryGain[c]
            let d = dry + c * maxFrames
            if g == tg {
                if g != 1 { for i in 0..<n { d[i] *= g } }
            } else {
                for i in 0..<n {
                    g = tg > g ? min(tg, g + step) : max(tg, g - step)
                    d[i] *= g
                }
                dryGain[c] = g
            }
        }

        // 4. Bypass mix and write out.
        let target = r.pointee.bypassTarget
        var mix = r.pointee.bypassMix
        let steady = mix == target
        if bassManaged {
            // SB3: mix into the wet buffers, limit the result (dry included: sub levels can be positive), write.
            for c in 0..<chans {
                let d = dry + c * maxFrames
                let w = wet + c * maxFrames
                if steady {
                    if target >= 1 { w.update(from: d, count: n) }
                } else {
                    var m = mix
                    for i in 0..<n {
                        m = target > m ? min(target, m + step) : max(target, m - step)
                        w[i] = m <= 0 ? w[i] : (m >= 1 ? d[i] : w[i] + (d[i] - w[i]) * m)
                    }
                }
            }
            if cur.limiterEnabled { _ = limit(cur, chans: chans, frames: n) }
            for c in 0..<chans {
                let out = outputs[c]
                let w = wet + c * maxFrames
                for i in 0..<n { out.base[(offset + i) * out.stride] = w[i].isFinite ? w[i] : 0 }
            }
            if !steady {
                for _ in 0..<n { mix = target > mix ? min(target, mix + step) : max(target, mix - step) }
                r.pointee.bypassMix = mix
            }
            r.pointee.renderedFrames &+= n
            return
        }
        for c in 0..<chans {
            let out = outputs[c]
            let d = dry + c * maxFrames
            let w = wet + c * maxFrames
            if steady {
                let src = target >= 1 ? d : w
                for i in 0..<n { out.base[(offset + i) * out.stride] = src[i] }
            } else {
                var m = mix
                for i in 0..<n {
                    m = target > m ? min(target, m + step) : max(target, m - step)
                    // m == 0 → wet exactly, m == 1 → dry exactly.
                    let v: Float = m <= 0 ? w[i] : (m >= 1 ? d[i] : w[i] + (d[i] - w[i]) * m)
                    out.base[(offset + i) * out.stride] = v
                }
            }
        }
        if !steady {
            for _ in 0..<n { mix = target > mix ? min(target, mix + step) : max(target, mix - step) }
            r.pointee.bypassMix = mix
        }
        r.pointee.renderedFrames &+= n
    }

    /// Linked limiter over `wet[0..<chans]` (instant attack, exponential release; bit-transparent below the
    /// threshold). Zeroes non-finite samples and returns true if it found any. Audio thread.
    @inline(__always)
    private func limit(_ cur: Slot, chans: Int, frames n: Int) -> Bool {
        let r = rt
        var nonFinite = false
        let t = cur.threshold
        let rel = cur.releaseCoef
        var env = r.pointee.env
        var limited = 0
        var minG = r.pointee.minGain
        // Below the threshold the limiter does nothing, so skip the per-sample envelope. A sub-threshold envelope never
        // affects a later sample either (only a peak above the threshold can lift it there), so an upper bound of it is
        // enough. The magnitude sum is finite only when every sample is.
        if env <= t {
            var top: Float = 0, sum: Float = 0
            for c in 0..<chans {
                var m: Float = 0, s: Float = 0
                vDSP_maxmgv(wet + c * maxFrames, 1, &m, vDSP_Length(n))
                vDSP_svemg(wet + c * maxFrames, 1, &s, vDSP_Length(n))
                top = max(top, m); sum += s
            }
            if sum.isFinite, top <= t {
                r.pointee.env = max(top, env * rel)
                return false
            }
        }
        for i in 0..<n {
            var peak: Float = 0
            for c in 0..<chans {
                let v = wet[c * maxFrames + i]
                if !v.isFinite { nonFinite = true; wet[c * maxFrames + i] = 0; continue }
                peak = max(peak, abs(v))
            }
            env = peak > env ? peak : max(peak, env * rel)
            if env > t {
                let g = t / env
                for c in 0..<chans {
                    let v = wet[c * maxFrames + i] * g
                    wet[c * maxFrames + i] = min(t, max(-t, v))
                }
                limited += 1
                if g < minG { minG = g }
            }
        }
        r.pointee.env = env
        r.pointee.limitedFrames &+= limited
        r.pointee.minGain = minG
        return nonFinite
    }

    // MARK: Offline convenience

    /// Offline helper (SB3): process planar `inputs` into `outputCount` new output channels (e.g. two inputs into
    /// mains + subwoofers). Not for the audio thread.
    public func process(inputs: [[Float]], outputCount: Int) -> [[Float]] {
        guard let frames = inputs.first?.count, frames > 0, outputCount > 0 else { return [] }
        precondition(inputs.allSatisfy { $0.count == frames })
        let ins = inputs.map { ch -> UnsafeMutablePointer<Float> in
            let p = UnsafeMutablePointer<Float>.allocate(capacity: frames)
            ch.withUnsafeBufferPointer { p.initialize(from: $0.baseAddress!, count: frames) }
            return p
        }
        let outs = (0..<outputCount).map { _ -> UnsafeMutablePointer<Float> in
            let p = UnsafeMutablePointer<Float>.allocate(capacity: frames); p.initialize(repeating: 0, count: frames); return p
        }
        defer { ins.forEach { $0.deallocate() }; outs.forEach { $0.deallocate() } }
        let ip = ins.map { EQChannelPointer(base: $0, stride: 1) }
        let op = outs.map { EQChannelPointer(base: $0, stride: 1) }
        ip.withUnsafeBufferPointer { i in
            op.withUnsafeBufferPointer { o in
                process(inputs: i.baseAddress!, inputCount: ins.count, outputs: o.baseAddress!, outputCount: outputCount,
                        frameCount: frames)
            }
        }
        return outs.map { Array(UnsafeBufferPointer(start: $0, count: frames)) }
    }

    /// Offline helper: process planar arrays in place (`channels.count` ins and outs). Not for the audio thread.
    public func process(_ channels: inout [[Float]]) {
        guard let frames = channels.first?.count, frames > 0 else { return }
        precondition(channels.allSatisfy { $0.count == frames })
        let n = channels.count
        let ptrs = UnsafeMutablePointer<EQChannelPointer>.allocate(capacity: n)
        defer { ptrs.deallocate() }
        let bufs = channels.map { ch -> UnsafeMutablePointer<Float> in
            let p = UnsafeMutablePointer<Float>.allocate(capacity: frames)
            ch.withUnsafeBufferPointer { p.initialize(from: $0.baseAddress!, count: frames) }
            return p
        }
        defer { bufs.forEach { $0.deallocate() } }
        for c in 0..<n { (ptrs + c).initialize(to: EQChannelPointer(base: bufs[c], stride: 1)) }
        process(inputs: ptrs, inputCount: n, outputs: ptrs, outputCount: n, frameCount: frames)
        for c in 0..<n { channels[c] = Array(UnsafeBufferPointer(start: bufs[c], count: frames)) }
    }
}
