import Foundation
import MPCore
import MPProfile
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
/// * **Latency.** Zero added frames (IIR, no look-ahead).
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

        public init(maxChannels: Int = 8, maxSections: Int = 32, maxFramesPerSlice: Int = 1024,
                    transitionSeconds: Double = 0.02, limiter: LimiterSettings = LimiterSettings(),
                    bypassMode: BypassMode = .levelMatched) {
            self.maxChannels = maxChannels
            self.maxSections = maxSections
            self.maxFramesPerSlice = maxFramesPerSlice
            self.transitionSeconds = transitionSeconds
            self.limiter = limiter
            self.bypassMode = bypassMode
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

        public var description: String {
            switch self {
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
        var gain: UnsafeMutablePointer<Float>      // [channel] linear preamp
        var bypassGain: UnsafeMutablePointer<Float> // [channel] linear level-matched bypass gain (≤ 1)
        var state: UnsafeMutablePointer<Double>    // [channel][section][z1 z2]
        var programChannels: Int                   // channel c uses program min(c, programChannels-1)
        var fadeFrames: Int                        // program crossfade (0 = immediate)
        var rampFrames: Int                        // bypass ramp
        var limiterEnabled: Bool
        var threshold: Float
        var releaseCoef: Float
        var resetOnAccept: Bool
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
    }

    static let slotCount = 4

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
    private let work: UnsafeMutablePointer<Double> // [frame]
    private let dryGain: UnsafeMutablePointer<Float> // [channel] current (ramping) bypass gain, audio thread only

    // Control-side state (guarded by `control`; never touched by the audio thread).
    private let control = NSLock()
    private var channelEQ: [EQSettings] = []
    private var profile: UUID?
    private var rate: Double
    private var bypassed = false
    private var mode: BypassMode
    private var levelDB: [Double] = [0]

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
            (slots + i).initialize(to: Slot(coeffs: c, sections: s, gain: g, bypassGain: bg, state: st, programChannels: 1,
                                            fadeFrames: 0, rampFrames: 0, limiterEnabled: false, threshold: 1, releaseCoef: 0,
                                            resetOnAccept: false))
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
        work = .allocate(capacity: maxFrames); work.initialize(repeating: 0, count: maxFrames)
        // Slot 0 = flat program, active from the start.
        write(program: Self.compile(channelEQ: [], sampleRate: rate), into: 0, reset: true)
    }

    deinit {
        for i in 0..<Self.slotCount {
            let s = slots[i]
            s.coeffs.deallocate(); s.sections.deallocate(); s.gain.deallocate(); s.bypassGain.deallocate(); s.state.deallocate()
        }
        slots.deallocate()
        lock.deallocate()
        mailbox.deallocate()
        rt.deallocate()
        dryGain.deallocate()
        dry.deallocate(); wet.deallocate(); old.deallocate(); work.deallocate()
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
    /// Added latency of this stage in frames. Always 0 (IIR filters, no look-ahead limiter).
    public var latencyFrames: Int { 0 }

    /// Apply a stereo EQ (left → channel 0, right → channel 1 and any further channels). `nil` = flat.
    /// - Parameter immediate: switch without crossfade (state is still warm-started). Use for offline work.
    public func setEQ(_ eq: StereoEQ?, profileID: UUID? = nil, immediate: Bool = false) throws {
        let channels: [EQSettings]
        if let eq { channels = eq.isLinked ? [eq.left] : [eq.left, eq.right] } else { channels = [] }
        try setEQ(channels: channels, profileID: profileID, immediate: immediate)
    }

    /// Apply a profile's effective EQ (`Profile.stereoEQ`, honouring per-channel overrides). `nil` = flat.
    public func setProfile(_ profile: Profile?, immediate: Bool = false) throws {
        try setEQ(profile?.stereoEQ, profileID: profile?.id, immediate: immediate)
    }

    /// Apply per-channel EQs: channel `c` uses `channels[min(c, count - 1)]`; empty = flat.
    public func setEQ(channels: [EQSettings], profileID: UUID? = nil, immediate: Bool = false) throws {
        try Self.validate(channels, maxSections: maxSec)
        control.lock(); defer { control.unlock() }
        channelEQ = channels
        profile = profileID
        post(Self.compile(channelEQ: channels, sampleRate: rate), reset: false, immediate: immediate)
    }

    /// Rebuild every coefficient for a new sample rate. The new program is installed with cleared filter
    /// state and no crossfade (a rate change always comes with a stream restart).
    public func setSampleRate(_ newRate: Double) throws {
        guard newRate > 0, newRate.isFinite else { throw ConfigurationError.invalidSampleRate(newRate) }
        control.lock(); defer { control.unlock() }
        rate = newRate
        post(Self.compile(channelEQ: channelEQ, sampleRate: rate), reset: true, immediate: true)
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
        post(Self.compile(channelEQ: channelEQ, sampleRate: rate), reset: true, immediate: true)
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

    /// Analytic response the renderer is expected to apply to `channel` (excluding the limiter).
    public func expectedResponse(on frequencies: [Double], channel: Int = 0) -> FrequencyResponse {
        let (eqs, r) = control.withLock { (channelEQ, rate) }
        guard !eqs.isEmpty else {
            return FrequencyResponse(frequencies: frequencies, magnitudeDB: frequencies.map { _ in 0 },
                                     phaseDeg: frequencies.map { _ in 0 })
        }
        let e = eqs[min(channel, eqs.count - 1)]
        return FilterCascade.response(filters: e.filters, preampDB: e.preampDB, frequencies: frequencies, sampleRate: r)
    }

    // MARK: Program compilation (control side)

    struct Program {
        var sections: [[Biquad]]
        var gains: [Float]
        var levelDB: [Double]
    }

    static func validate(_ channels: [EQSettings], maxSections: Int) throws {
        for (c, e) in channels.enumerated() {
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

    static func compile(channelEQ: [EQSettings], sampleRate: Double) -> Program {
        if channelEQ.isEmpty { return Program(sections: [[]], gains: [1], levelDB: [0]) }
        return Program(sections: channelEQ.map { e in e.filters.filter(\.enabled).map { Biquad(filter: $0, sampleRate: sampleRate) } },
                       gains: channelEQ.map { Float(pow(10, $0.preampDB / 20)) },
                       levelDB: channelEQ.map { levelMatchDB($0, sampleRate: sampleRate) })
    }

    /// Caller holds `control`.
    private func post(_ program: Program, reset: Bool, immediate: Bool) {
        levelDB = program.levelDB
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
            s.pointee.bypassGain[c] = lv == 0 ? 1 : Float(pow(10, lv / 20))
            let base = s.pointee.coeffs + c * maxSec * 5
            for (k, b) in secs.enumerated() {
                let p = base + k * 5
                p[0] = b.b0; p[1] = b.b1; p[2] = b.b2; p[3] = b.a1; p[4] = b.a2
            }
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
                r.pointee.env = 0
                r.pointee.bypassMix = r.pointee.bypassTarget
                for c in 0..<maxCh {
                    dryGain[c] = r.pointee.matched ? next.pointee.bypassGain[min(c, next.pointee.programChannels - 1)] : 1
                }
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
        for k in 0..<count {
            let c = coeffs + k * 5
            let b0 = c[0], b1 = c[1], b2 = c[2], a1 = c[3], a2 = c[4]
            let z = state + k * 2
            var z1 = z[0], z2 = z[1]
            for i in 0..<frames {
                let x = work[i]
                let y = b0 * x + z1
                z1 = b1 * x - a1 * y + z2
                z2 = b2 * x - a2 * y
                work[i] = y
            }
            // Flush denormal-range state so silence never costs extra CPU.
            if abs(z1) < 1e-30 { z1 = 0 }
            if abs(z2) < 1e-30 { z2 = 0 }
            z[0] = z1; z[1] = z2
        }
        for i in 0..<frames { output[i] = Float(work[i]) * gain }
    }

    private func slice(_ inputs: UnsafePointer<EQChannelPointer>, _ inCount: Int,
                       _ outputs: UnsafePointer<EQChannelPointer>, _ outCount: Int, offset: Int, frames n: Int) {
        syncMailbox()
        let r = rt
        let chans = min(outCount, maxCh)
        let cur = slots[r.pointee.current]
        let fading = r.pointee.previous >= 0
        let prev = slots[fading ? r.pointee.previous : r.pointee.current]

        // 1. Gather dry input (channel map), run cascades.
        for c in 0..<chans {
            let d = dry + c * maxFrames
            if chans == 1 && inCount >= 2 {
                let a = inputs[0], b = inputs[1]
                for i in 0..<n { d[i] = 0.5 * (a.base[(offset + i) * a.stride] + b.base[(offset + i) * b.stride]) }
            } else {
                let src = inputs[min(c, inCount - 1)]
                for i in 0..<n { d[i] = src.base[(offset + i) * src.stride] }
            }
            let pc = min(c, cur.programChannels - 1)
            let w = wet + c * maxFrames
            Self.cascade(cur.coeffs + pc * maxSec * 5, cur.sections[pc], cur.state + c * maxSec * 2, cur.gain[pc],
                         d, w, work, n)
            if fading {
                let pp = min(c, prev.programChannels - 1)
                let o = old + c * maxFrames
                Self.cascade(prev.coeffs + pp * maxSec * 5, prev.sections[pp], prev.state + c * maxSec * 2, prev.gain[pp],
                             d, o, work, n)
                let len = Float(max(1, r.pointee.fadeLen))
                let pos = r.pointee.fadePos
                for i in 0..<n {
                    let t = min(1, Float(pos + i + 1) / len)
                    w[i] = o[i] + (w[i] - o[i]) * t
                }
            }
        }
        if fading {
            r.pointee.fadePos += n
            if r.pointee.fadePos >= r.pointee.fadeLen { r.pointee.previous = -1 }
        }

        // 2. Guard: NaN/Inf check + linked limiter on the wet path.
        var nonFinite = false
        if cur.limiterEnabled {
            let t = cur.threshold
            let rel = cur.releaseCoef
            var env = r.pointee.env
            var limited = 0
            var minG = r.pointee.minGain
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
        } else {
            for c in 0..<chans {
                let w = wet + c * maxFrames
                for i in 0..<n where !w[i].isFinite { w[i] = 0; nonFinite = true }
            }
        }
        if nonFinite {
            cur.state.update(repeating: 0, count: maxCh * maxSec * 2)
            if fading { prev.state.update(repeating: 0, count: maxCh * maxSec * 2) }
            r.pointee.env = 0
            r.pointee.nonFinite &+= 1
        }

        // 3. Level-matched bypass gain on the dry path (ramped; exactly ×1 when the target is 0 dB).
        let step: Float = cur.rampFrames > 0 ? 1 / Float(cur.rampFrames) : 1
        let matched = r.pointee.matched
        for c in 0..<chans {
            let tg: Float = matched ? cur.bypassGain[min(c, cur.programChannels - 1)] : 1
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

    // MARK: Offline convenience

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
