import Foundation

// Loudness of the corrected output (T75): ITU-R BS.1770-4 / EBU R 128 momentary (400 ms), short-term (3 s) and
// integrated (gated) loudness of what the engine writes to the main output channels, at the same point as the level
// meter (after the EQ, the safety limiter and the post insert).
//
// Split for realtime safety, like the live spectrum (`OutputSpectrum.swift`):
//
// * IO thread (`LoudnessRingRT.process`, called from `RenderState.renderCycle` next to `meter()`): runs the two-stage
//   K-weighting pre-filter per channel (Double state), sums the squared filtered samples over the channels (all channel
//   weights 1.0: the engine does not know surround roles) and, every 100 ms sub-block, pushes the sub-block's
//   channel-summed mean square into a preallocated single-producer ring. Each slot is one 64-bit word holding the
//   sub-block index (low 32 bits) and the value (Float32), so the reader can tell a slot that is not visible yet from
//   a written one without fences. Cost: two biquads per channel per sample plus a few word stores per 100 ms; no
//   allocation, no locks, no ARC. It always runs (integration needs every block), not only while polled.
// * Any other thread (`LoudnessMeter.update`, called from `CorrectionEngine.status`, i.e. on every UI poll and every
//   watchdog tick): drains the ring under a lock, forms the 400 ms gating blocks (4 sub-blocks, so 75 % overlap) and the
//   3 s short-term window from the newest sub-blocks, and adds every block above the absolute gate to a histogram
//   (`LoudnessHistogram`, 0.01 LU bins with the exact energy per bin), so integrating an arbitrarily long programme takes
//   constant memory and the relative gate costs one pass over the bins (only when a block was added).
//
// Integration window of the always-on meter ("programme"): LUFS-I integrates since the last reset. Resets: when the
// output was silent (every 400 ms block below the −70 LUFS absolute gate) for ≥ 3 s and audio resumes; when the output
// device, the active profile or the bypass state changes (`ProgrammeKey`; bypass changes the level); and on request
// (`CorrectionEngine.resetOutputLoudness()`, the readout's click). An engine restart on the same output (format change,
// wake) keeps the integration and only restarts the 400 ms / 3 s windows. Integrated reads nil ("—") until a block has
// passed the gates.

/// Loudness of the corrected output (LUFS = LKFS, BS.1770-4).
///
/// Scale note: the −0.691 dB constant of BS.1770 cancels the K-filter's +0.691 dB gain at 1 kHz, so a 1 kHz sine reads
/// the dB of its channel-summed mean square: a stereo sine of peak level A dBFS on both channels reads A LUFS (its RMS
/// is A − 3.01 dBFS per channel, so LUFS ≈ per-channel dBFS RMS + 3.01 for identical channels and ≈ dBFS RMS for a
/// single channel). Music reads within a few LU of that, depending on its bass content.
public struct OutputLoudness: Sendable, Equatable {
    /// Absolute gate (BS.1770-4): blocks at or below it are silence.
    public static let absoluteGateLUFS = -70.0
    /// Relative gate below the absolute-gated loudness, LU.
    public static let relativeGateLU = -10.0
    /// Reported for silence (and anything below it).
    public static let floorLUFS = -120.0

    /// Momentary loudness (last 400 ms), ≥ `floorLUFS`; nil until 400 ms of output was measured.
    public var momentaryLUFS: Double?
    /// Short-term loudness (last 3 s), ≥ `floorLUFS`; nil until 3 s of output was measured.
    public var shortTermLUFS: Double?
    /// Integrated (gated) loudness since the last reset; nil until a 400 ms block passed the gates.
    public var integratedLUFS: Double?
    /// Output time since the last reset of the integration, seconds.
    public var integrationSeconds: Double

    public init(momentaryLUFS: Double? = nil, shortTermLUFS: Double? = nil, integratedLUFS: Double? = nil,
                integrationSeconds: Double = 0) {
        self.momentaryLUFS = momentaryLUFS; self.shortTermLUFS = shortTermLUFS; self.integratedLUFS = integratedLUFS
        self.integrationSeconds = integrationSeconds
    }

    /// Loudness of a channel-summed mean square (−∞ for 0).
    public static func lufs(meanSquare z: Double) -> Double {
        z > 0 ? -0.691 + 10 * log10(z) : -.infinity
    }
}

// MARK: - K-weighting

/// The BS.1770-4 K-weighting pre-filter: a high shelf (+4 dB above ≈ 1.7 kHz, modelling the head) followed by the
/// RLB high-pass (≈ 38 Hz). Coefficients come from the analog prototypes through the bilinear transform with
/// pre-warping, so they hold at any rate; at 48 kHz they equal the table in BS.1770-4 to 1e-8.
public enum KWeighting {
    /// Normalised biquad (a0 = 1): y = b0·x + b1·x₋₁ + b2·x₋₂ − a1·y₋₁ − a2·y₋₂.
    public struct Coefficients: Sendable, Equatable {
        public var b0, b1, b2, a1, a2: Double
    }

    /// Stage 1: high shelf.
    public static func shelf(sampleRate fs: Double) -> Coefficients {
        let f0 = 1681.974450955533, gainDB = 3.999843853973347, q = 0.7071752369554196
        let k = tan(Double.pi * f0 / fs)
        let vh = pow(10, gainDB / 20), vb = pow(vh, 0.4996667741545416)
        let a0 = 1 + k / q + k * k
        return Coefficients(b0: (vh + vb * k / q + k * k) / a0, b1: 2 * (k * k - vh) / a0,
                            b2: (vh - vb * k / q + k * k) / a0, a1: 2 * (k * k - 1) / a0, a2: (1 - k / q + k * k) / a0)
    }

    /// Stage 2: RLB high-pass (numerator 1, −2, 1 as in BS.1770-4).
    public static func highPass(sampleRate fs: Double) -> Coefficients {
        let f0 = 38.13547087602444, q = 0.5003270373238773
        let k = tan(Double.pi * f0 / fs)
        let a0 = 1 + k / q + k * k
        return Coefficients(b0: 1, b1: -2, b2: 1, a1: 2 * (k * k - 1) / a0, a2: (1 - k / q + k * k) / a0)
    }

    /// Power gain (dB) of the cascade at `frequency` (tests, docs).
    public static func gainDB(at frequency: Double, sampleRate fs: Double) -> Double {
        func mag2(_ c: Coefficients) -> Double {
            let w = 2 * Double.pi * frequency / fs
            let (c1, s1, c2, s2) = (cos(w), sin(w), cos(2 * w), sin(2 * w))
            let nr = c.b0 + c.b1 * c1 + c.b2 * c2, ni = -(c.b1 * s1 + c.b2 * s2)
            let dr = 1 + c.a1 * c1 + c.a2 * c2, di = -(c.a1 * s1 + c.a2 * s2)
            return (nr * nr + ni * ni) / (dr * dr + di * di)
        }
        return 10 * log10(mag2(shelf(sampleRate: fs)) * mag2(highPass(sampleRate: fs)))
    }
}

// MARK: - IO side

/// Preallocated state of the IO-side loudness path (K-filter, sub-block accumulator, sub-block ring) for one stream.
/// Producer: the IO thread through `rt`. Consumer: one `LoudnessMeter` at a time.
public final class LoudnessRing: @unchecked Sendable {
    /// Sub-block length (s): gating blocks are 4 sub-blocks (400 ms, 75 % overlap), short-term 30.
    public static let subBlockSeconds = 0.1
    /// Ring size in sub-blocks (power of two): 6.8 min, far beyond the watchdog's 1 s drain period.
    public static let capacity = 4096

    let rt: LoudnessRingRT
    /// Identity of this stream's ring for the consumer (a new ring restarts the sliding windows).
    let id = UUID()
    let channelCapacity: Int

    public init(channels: Int, sampleRate: Double) {
        channelCapacity = max(1, channels)
        let state = UnsafeMutablePointer<Double>.allocate(capacity: 4 * channelCapacity)
        state.initialize(repeating: 0, count: 4 * channelCapacity)
        let coeffs = UnsafeMutablePointer<Double>.allocate(capacity: 10); coeffs.initialize(repeating: 0, count: 10)
        let scalars = UnsafeMutablePointer<Double>.allocate(capacity: 3); scalars.initialize(repeating: 0, count: 3)
        let ints = UnsafeMutablePointer<Int>.allocate(capacity: 3); ints.initialize(repeating: 0, count: 3)
        let buf = UnsafeMutablePointer<UInt64>.allocate(capacity: Self.capacity)
        buf.initialize(repeating: UInt64.max, count: Self.capacity)
        rt = LoudnessRingRT(state: state, channels: channelCapacity, coeffs: coeffs, scalars: scalars, ints: ints,
                            buffer: buf, mask: Self.capacity - 1)
        setSampleRate(sampleRate)
    }

    deinit {
        rt.state.deallocate(); rt.coeffs.deallocate(); rt.scalars.deallocate(); rt.ints.deallocate(); rt.buffer.deallocate()
    }

    /// Sets the rate (coefficients, sub-block length) and clears the filter and accumulator. Call while the stream is
    /// stopped (or before it starts).
    public func setSampleRate(_ rate: Double) {
        let fs = rate > 0 ? rate : 48_000
        let s = KWeighting.shelf(sampleRate: fs), h = KWeighting.highPass(sampleRate: fs)
        for (i, v) in [s.b0, s.b1, s.b2, s.a1, s.a2, h.b0, h.b1, h.b2, h.a1, h.a2].enumerated() { rt.coeffs[i] = v }
        rt.state.update(repeating: 0, count: 4 * channelCapacity)
        rt.scalars[0] = 0                                            // sub-block accumulator
        rt.scalars[2] = fs                                           // rate
        rt.ints[1] = 0                                               // frames in the accumulator
        rt.ints[2] = max(1, Int((fs * Self.subBlockSeconds).rounded()))   // sub-block frames
    }

    /// Sub-blocks pushed so far (monotonic).
    public var subBlocksWritten: Int { rt.ints[0] }

    /// Runs `channels` through the IO path (tests and offline measurement), in chunks of at most `chunk` frames.
    public func process(_ channels: [[Float]], chunk: Int = 512) {
        guard let n = channels.map(\.count).min(), n > 0 else { return }
        let nc = channels.count
        let planar = UnsafeMutablePointer<Float>.allocate(capacity: nc * n)
        let ptrs = UnsafeMutablePointer<EQChannelPointer>.allocate(capacity: max(1, nc))
        defer { planar.deallocate(); ptrs.deallocate() }
        for c in 0..<nc { channels[c].withUnsafeBufferPointer { (planar + c * n).initialize(from: $0.baseAddress!, count: n) } }
        var done = 0
        while done < n {
            let k = min(chunk, n - done)
            for c in 0..<nc { ptrs[c] = EQChannelPointer(base: planar + c * n + done, stride: 1) }
            rt.process(ptrs, count: nc, frames: k)
            done += k
        }
    }
}

extension LoudnessRing {
    /// The IO thread's call on caller-owned channel pointers (cost measurements).
    @_spi(Testing)
    public func processForTesting(_ channels: UnsafeMutablePointer<EQChannelPointer>, count: Int, frames: Int) {
        rt.process(channels, count: count, frames: frames)
    }
}

/// The ring as the IO thread sees it: raw pointers only (no class access, no ARC).
struct LoudnessRingRT {
    /// Per channel: shelf z1, z2, high-pass z1, z2.
    let state: UnsafeMutablePointer<Double>
    let channels: Int
    /// shelf b0 b1 b2 a1 a2, high-pass b0 b1 b2 a1 a2.
    let coeffs: UnsafeMutablePointer<Double>
    /// [0] sub-block accumulator (Σ over channels of squared K-weighted samples), [1] unused, [2] rate.
    let scalars: UnsafeMutablePointer<Double>
    /// [0] sub-blocks written (index stored after the slot), [1] frames in the accumulator, [2] sub-block frames.
    let ints: UnsafeMutablePointer<Int>
    /// Slot = sub-block index (low 32 bits) << 32 | Float32 bits of its channel-summed mean square.
    let buffer: UnsafeMutablePointer<UInt64>
    let mask: Int

    @inline(__always)
    static func pack(index: Int, meanSquare: Double) -> UInt64 {
        UInt64(UInt32(truncatingIfNeeded: index)) << 32 | UInt64(Float(meanSquare).bitPattern)
    }

    /// No denormal tails in silence; a non-finite sample must not poison the filter for good.
    @inline(__always)
    private static func settled(_ z: Double) -> Double { abs(z) > 1e-30 && z.isFinite ? z : 0 }

    /// K-weights channels a and b together (state: a's four values, then b's) and returns their summed squares.
    @inline(__always)
    private func pair(_ a: EQChannelPointer, _ b: EQChannelPointer, _ st: UnsafeMutablePointer<Double>, from start: Int,
                      frames: Int) -> Double {
        let b0 = coeffs[0], b1 = coeffs[1], b2 = coeffs[2], a1 = coeffs[3], a2 = coeffs[4]
        let c0 = coeffs[5], c1 = coeffs[6], c2 = coeffs[7], d1 = coeffs[8], d2 = coeffs[9]
        var s1 = SIMD2(st[0], st[4]), s2 = SIMD2(st[1], st[5]), h1 = SIMD2(st[2], st[6]), h2 = SIMD2(st[3], st[7])
        var sum = SIMD2<Double>.zero
        for i in start..<(start + frames) {
            let v = SIMD2(Double(a.base[i * a.stride]), Double(b.base[i * b.stride]))
            let y = b0 * v + s1
            s1 = b1 * v - a1 * y + s2
            s2 = b2 * v - a2 * y
            let z = c0 * y + h1
            h1 = c1 * y - d1 * z + h2
            h2 = c2 * y - d2 * z
            sum += z * z
        }
        st[0] = Self.settled(s1.x); st[1] = Self.settled(s2.x); st[2] = Self.settled(h1.x); st[3] = Self.settled(h2.x)
        st[4] = Self.settled(s1.y); st[5] = Self.settled(s2.y); st[6] = Self.settled(h1.y); st[7] = Self.settled(h2.y)
        return sum.x + sum.y
    }

    /// K-weights `count` channels of `frames` frames and accumulates them into 100 ms sub-blocks (IO thread).
    @inline(__always)
    func process(_ chans: UnsafeMutablePointer<EQChannelPointer>, count: Int, frames: Int) {
        guard frames > 0 else { return }
        let nc = min(count, channels)
        let b0 = coeffs[0], b1 = coeffs[1], b2 = coeffs[2], a1 = coeffs[3], a2 = coeffs[4]
        let c0 = coeffs[5], c1 = coeffs[6], c2 = coeffs[7], d1 = coeffs[8], d2 = coeffs[9]
        let sbf = max(1, ints[2])
        var acc = scalars[0], have = ints[1]
        var done = 0
        while done < frames {
            let seg = min(frames - done, max(1, sbf - have))
            var sum = 0.0
            var c = 0
            while c + 1 < nc {   // two channels per pass
                sum += pair(chans[c], chans[c + 1], state + 4 * c, from: done, frames: seg)
                c += 2
            }
            if c < nc {
                let p = chans[c], st = state + 4 * c
                var s1 = st[0], s2 = st[1], h1 = st[2], h2 = st[3]
                var x = p.base + done * p.stride
                for _ in 0..<seg {
                    let v = Double(x.pointee)
                    let y = b0 * v + s1
                    s1 = b1 * v - a1 * y + s2
                    s2 = b2 * v - a2 * y
                    let z = c0 * y + h1
                    h1 = c1 * y - d1 * z + h2
                    h2 = c2 * y - d2 * z
                    sum += z * z
                    x += p.stride
                }
                st[0] = Self.settled(s1); st[1] = Self.settled(s2); st[2] = Self.settled(h1); st[3] = Self.settled(h2)
            }
            if !sum.isFinite { sum = 0 }
            acc += sum; have += seg; done += seg
            if have >= sbf {
                let w = ints[0]
                buffer[w & mask] = Self.pack(index: w, meanSquare: acc / Double(sbf))
                ints[0] = w &+ 1
                acc = 0; have = 0
            }
        }
        scalars[0] = acc; ints[1] = have
    }
}

// MARK: - Gating histogram

/// Histogram of 400 ms block loudness for gated integration (BS.1770-4) in constant memory: 0.01 LU bins from the
/// absolute gate to +20 LUFS (louder blocks go into the top bin), each holding its block count and the exact sum of
/// the blocks' mean squares. The absolute-gated mean (hence the relative gate) is exact; the relative gate is applied
/// per bin (the bin holding the threshold counts when its centre is above it), so the result is within a few
/// thousandths of an LU of the exact block-list integration.
public struct LoudnessHistogram: Sendable, Equatable {
    public static let binLU = 0.01
    public static let topLUFS = 20.0
    static let binCount = Int(((topLUFS - OutputLoudness.absoluteGateLUFS) / binLU).rounded())

    private var counts: [Int]
    private var energy: [Double]
    public private(set) var blockCount = 0
    private var totalEnergy = 0.0

    public init() {
        counts = [Int](repeating: 0, count: Self.binCount)
        energy = [Double](repeating: 0, count: Self.binCount)
    }

    static func bin(_ l: Double) -> Int {
        min(binCount - 1, max(0, Int(((l - OutputLoudness.absoluteGateLUFS) / binLU).rounded(.down))))
    }

    /// Adds a block (channel-summed mean square `z`); blocks at or below the absolute gate are dropped.
    public mutating func add(meanSquare z: Double) {
        let l = OutputLoudness.lufs(meanSquare: z)
        guard l > OutputLoudness.absoluteGateLUFS, z.isFinite else { return }
        let b = Self.bin(l)
        counts[b] += 1; energy[b] += z
        blockCount += 1; totalEnergy += z
    }

    public mutating func removeAll() {
        guard blockCount > 0 else { return }
        for i in counts.indices { counts[i] = 0; energy[i] = 0 }
        blockCount = 0; totalEnergy = 0
    }

    /// Gated integrated loudness, nil without a block above the absolute gate.
    public var integratedLUFS: Double? {
        guard blockCount > 0 else { return nil }
        let gate = OutputLoudness.lufs(meanSquare: totalEnergy / Double(blockCount)) + OutputLoudness.relativeGateLU
        var n = 0, e = 0.0
        let first = Self.bin(gate)
        let centre = OutputLoudness.absoluteGateLUFS + (Double(first) + 0.5) * Self.binLU
        let start = gate < OutputLoudness.absoluteGateLUFS ? 0 : (centre > gate ? first : first + 1)
        if start < Self.binCount {
            for i in start..<Self.binCount where counts[i] > 0 { n += counts[i]; e += energy[i] }
        }
        guard n > 0 else { return nil }
        return OutputLoudness.lufs(meanSquare: e / Double(n))
    }

    /// Exact gated integration of a block list (reference for tests).
    public static func exactIntegratedLUFS(blockMeanSquares zs: [Double]) -> Double? {
        let a = zs.filter { OutputLoudness.lufs(meanSquare: $0) > OutputLoudness.absoluteGateLUFS }
        guard !a.isEmpty else { return nil }
        let gate = OutputLoudness.lufs(meanSquare: a.reduce(0, +) / Double(a.count)) + OutputLoudness.relativeGateLU
        let r = a.filter { OutputLoudness.lufs(meanSquare: $0) > gate }
        guard !r.isEmpty else { return nil }
        return OutputLoudness.lufs(meanSquare: r.reduce(0, +) / Double(r.count))
    }
}

// MARK: - Consumer

/// Turns the sub-blocks of a `LoudnessRing` into momentary, short-term and integrated loudness (thread-safe; never on
/// the IO thread). One meter lives for the engine's lifetime and follows the current stream's ring.
public final class LoudnessMeter: @unchecked Sendable {
    /// Silence (every block below the absolute gate) this long, then audio, starts a new programme.
    public static let silenceResetSeconds = 3.0
    static let blockSubBlocks = 4
    static let shortTermSubBlocks = 30
    static var silenceResetSteps: Int { Int((silenceResetSeconds / LoudnessRing.subBlockSeconds).rounded()) }

    /// What resets the integration when it changes: output device, active profile, bypass.
    public struct ProgrammeKey: Equatable, Sendable {
        public var outputUID: String?
        public var profileID: UUID?
        public var bypassed: Bool
        public init(outputUID: String?, profileID: UUID?, bypassed: Bool) {
            self.outputUID = outputUID; self.profileID = profileID; self.bypassed = bypassed
        }
    }

    private let lock = NSLock()
    private var source: UUID?
    private var readIndex = 0
    private var key: ProgrammeKey?
    /// Newest sub-block mean squares (circular, `shortTermSubBlocks` long).
    private var window = [Double](repeating: 0, count: LoudnessMeter.shortTermSubBlocks)
    private var windowCount = 0
    private var silentSteps = 0
    /// Sub-blocks since the last reset; blocks count once 4 lie inside the programme.
    private var stepsSinceReset = 0
    private var histogram = LoudnessHistogram()
    private var cachedIntegrated: Double?
    private var integratedDirty = false
    /// Programmes started (resets of any kind; for tests).
    public private(set) var resets = 0

    public init() {}

    /// Drains `ring` (switching to it if it is a new stream's) and returns the current reading. When `key` differs
    /// from the previous call's, the integration restarts after the pending sub-blocks were counted.
    @discardableResult
    public func update(from ring: LoudnessRing, key: ProgrammeKey? = nil) -> OutputLoudness {
        lock.withLock {
            if source != ring.id {
                source = ring.id; readIndex = 0; windowCount = 0; silentSteps = 0
            }
            drain(ring.rt)
            if let key {
                if let old = self.key, old != key { resetLocked(includeRecent: false) }
                self.key = key
            }
            return readingLocked()
        }
    }

    /// Restarts the integration (manual reset). The momentary and short-term windows keep running.
    public func reset() { lock.withLock { resetLocked(includeRecent: false) } }

    /// The last reading without draining.
    public var reading: OutputLoudness { lock.withLock { readingLocked() } }

    /// Feeds one 100 ms sub-block's channel-summed K-weighted mean square (tests; the ring path calls this too).
    public func push(subBlockMeanSquare z: Double) { lock.withLock { pushLocked(z) } }

    private func drain(_ rt: LoudnessRingRT) {
        let w = rt.ints[0]
        if w - readIndex > LoudnessRing.capacity - 8 {   // overrun (not drained for minutes): skip ahead
            readIndex = w - LoudnessRing.capacity / 2
            windowCount = 0
        }
        while readIndex < w {
            let word = rt.buffer[readIndex & rt.mask]
            guard UInt32(truncatingIfNeeded: word >> 32) == UInt32(truncatingIfNeeded: readIndex) else { break }   // not visible yet
            pushLocked(Double(Float(bitPattern: UInt32(truncatingIfNeeded: word))))
            readIndex += 1
        }
    }

    private func pushLocked(_ z0: Double) {
        let z = z0.isFinite && z0 > 0 ? z0 : 0
        window[windowCount % Self.shortTermSubBlocks] = z
        windowCount += 1
        stepsSinceReset += 1
        guard windowCount >= Self.blockSubBlocks else { return }
        let m = mean(last: Self.blockSubBlocks)
        let l = OutputLoudness.lufs(meanSquare: m)
        if !(l > OutputLoudness.absoluteGateLUFS) {
            silentSteps += 1
            return
        }
        if silentSteps >= Self.silenceResetSteps { resetLocked(includeRecent: true) }
        silentSteps = 0
        if stepsSinceReset >= Self.blockSubBlocks {
            histogram.add(meanSquare: m)
            integratedDirty = true
        }
    }

    /// `includeRecent`: the newest block already belongs to the new programme (silence before it).
    private func resetLocked(includeRecent: Bool) {
        histogram.removeAll()
        cachedIntegrated = nil; integratedDirty = false
        stepsSinceReset = includeRecent ? Self.blockSubBlocks : 0
        resets += 1
    }

    private func mean(last n: Int) -> Double {
        var s = 0.0
        for k in 1...n { s += window[(windowCount - k) % Self.shortTermSubBlocks] }
        return s / Double(n)
    }

    private func readingLocked() -> OutputLoudness {
        if integratedDirty { cachedIntegrated = histogram.integratedLUFS; integratedDirty = false }
        func clamp(_ l: Double) -> Double { max(OutputLoudness.floorLUFS, l) }
        return OutputLoudness(
            momentaryLUFS: windowCount >= Self.blockSubBlocks ? clamp(OutputLoudness.lufs(meanSquare: mean(last: Self.blockSubBlocks))) : nil,
            shortTermLUFS: windowCount >= Self.shortTermSubBlocks ? clamp(OutputLoudness.lufs(meanSquare: mean(last: Self.shortTermSubBlocks))) : nil,
            integratedLUFS: cachedIntegrated,
            integrationSeconds: Double(stepsSinceReset) * LoudnessRing.subBlockSeconds)
    }

    /// Loudness of a finished signal through the engine's IO-side path (offline; tests and tools). Channels are
    /// summed with weight 1.0.
    public static func measure(_ channels: [[Float]], sampleRate: Double) -> OutputLoudness {
        let ring = LoudnessRing(channels: channels.count, sampleRate: sampleRate)
        let meter = LoudnessMeter()
        let n = channels.map(\.count).min() ?? 0
        let step = Int(sampleRate * 10)   // drain every 10 s of audio (the ring holds minutes)
        var start = 0
        while start < n {
            let end = min(n, start + step)
            ring.process(channels.map { Array($0[start..<end]) })
            meter.update(from: ring)
            start = end
        }
        return meter.update(from: ring)
    }
}
