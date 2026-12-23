import Accelerate
import Darwin
import Foundation

// Live spectrum of the corrected output (T56): the IO thread copies a mono sum of what it writes to the main output
// channels into a preallocated single-producer ring (`SpectrumRing`); the UI polls `CorrectionEngine.outputSpectrum`,
// which copies the newest window out of the ring and analyses it (Hann window, real FFT, fractional-octave bands) on
// the caller's thread with preallocated Accelerate buffers (`SpectrumAnalyzer`). The audio thread never waits,
// allocates or touches ARC for this; it only writes while a reader polled within the last `armSeconds`.

/// One analysed spectrum: power per fractional-octave band, in dBFS where a full-scale sine reads 0 dB in its band.
public struct SpectrumSnapshot: Sendable, Equatable {
    /// Level reported for silent bands.
    public static let floorDB = -120.0

    /// Band centres (Hz), ascending: 1 kHz · 2^(k / bandsPerOctave), covering 20 Hz–20 kHz.
    public var frequencies: [Double]
    /// Band power in dBFS (sine-referenced; ≥ `floorDB`), one per frequency.
    public var levelsDB: [Double]
    public var bandsPerOctave: Int
    /// Rate the analysed audio ran at (0 for synthetic data).
    public var sampleRate: Double
    /// Made-up data (previews, safe mode) rather than a measurement of the output.
    public var isSynthetic: Bool

    public init(frequencies: [Double], levelsDB: [Double], bandsPerOctave: Int, sampleRate: Double, isSynthetic: Bool = false) {
        self.frequencies = frequencies; self.levelsDB = levelsDB; self.bandsPerOctave = bandsPerOctave
        self.sampleRate = sampleRate; self.isSynthetic = isSynthetic
    }

    /// Band centres 1 kHz · 2^(k/b) from the first at or above ~20 Hz to the last at or below ~20 kHz (a band whose
    /// centre lies within half a band of the ends is kept), so 1 kHz is always a centre.
    public static func bandCentres(bandsPerOctave: Int) -> [Double] {
        let b = Double(max(1, bandsPerOctave))
        let half = pow(2, 0.5 / b)
        let lo = Int((b * log2(20 / half / 1000)).rounded(.up)), hi = Int((b * log2(20_000 * half / 1000)).rounded(.down))
        return (lo...hi).map { 1000 * pow(2, Double($0) / b) }
    }

    /// The loudest band (nil when empty).
    public var peak: (frequency: Double, levelDB: Double)? {
        guard let i = levelsDB.indices.max(by: { levelsDB[$0] < levelsDB[$1] }) else { return nil }
        return (frequencies[i], levelsDB[i])
    }
}

/// Lock-free single-producer / single-consumer ring of mono-summed output samples (T56).
///
/// Producer: the IO thread, through the raw-pointer view `rt` (`SpectrumRingRT.write`), plain word stores only.
/// Consumer: one reader at a time (`SpectrumAnalyzer` holds a lock while reading). The write index is a monotonic
/// frame count stored after the samples; the reader copies a window ending `publishLagFrames` behind it and re-reads
/// the index afterwards to detect an overrun (the window is ≤ ¼ of the capacity, so that needs the writer to lap the
/// reader during a copy of a few microseconds). The lag also keeps the reader away from samples whose stores may not
/// be visible yet (no fences are available without the Synchronization module, which needs macOS 15).
public final class SpectrumRing: @unchecked Sendable {
    /// Ring size in frames (power of two): 2.7 s at 48 kHz, 0.68 s at 192 kHz (4 × the largest analysis window).
    public static let capacity = 131_072
    /// Frames the reader stays behind the producer (at most one IO buffer in practice).
    public static let publishLagFrames = 512
    /// How long the producer keeps writing after a reader polled.
    public static let armSeconds = 1.0

    let rt: SpectrumRingRT
    private let ticksPerSecond: Double
    /// Reader side: frame index from which the ring holds fresh data (older samples are stale after an idle period).
    private var freshFrom = 0

    public init() {
        let buf = UnsafeMutablePointer<Float>.allocate(capacity: Self.capacity)
        buf.initialize(repeating: 0, count: Self.capacity)
        let w = UnsafeMutablePointer<Int>.allocate(capacity: 1); w.initialize(to: 0)
        let until = UnsafeMutablePointer<UInt64>.allocate(capacity: 1); until.initialize(to: 0)
        rt = SpectrumRingRT(buffer: buf, mask: Self.capacity - 1, writeIndex: w, wantedUntil: until)
        var tb = mach_timebase_info_data_t()
        mach_timebase_info(&tb)
        ticksPerSecond = 1e9 * Double(tb.denom) / Double(tb.numer)
    }

    deinit {
        rt.buffer.deallocate(); rt.writeIndex.deallocate(); rt.wantedUntil.deallocate()
    }

    /// Frames written so far (monotonic).
    public var framesWritten: Int { rt.writeIndex.pointee }

    /// Asks the producer to keep writing for `armSeconds`. When it had stopped, the samples already in the ring are
    /// stale and are treated as silence until overwritten. Reader side (not thread-safe against another reader).
    public func arm(now: UInt64 = mach_absolute_time()) {
        if rt.wantedUntil.pointee <= now { freshFrom = rt.writeIndex.pointee }
        rt.wantedUntil.pointee = now &+ UInt64(Self.armSeconds * ticksPerSecond)
    }

    /// Copies the newest `count` frames (ending `lag` frames behind the producer) into `out`, zero-filling what was
    /// never written or is stale. Returns false on an overrun (caller keeps its previous result). Reader side.
    @discardableResult
    public func copyLatest(into out: UnsafeMutablePointer<Float>, count: Int, lag: Int = SpectrumRing.publishLagFrames) -> Bool {
        let n = min(count, Self.capacity / 4)
        let w0 = rt.writeIndex.pointee
        let end = max(0, w0 - lag)
        let start = end - n
        let valid = max(start, freshFrom, 0)
        let zeros = min(n, valid - start)
        if zeros > 0 { out.update(repeating: 0, count: zeros) }
        var i = valid
        while i < end {
            let k = i & rt.mask
            let run = min(end - i, Self.capacity - k)
            (out + (i - start)).update(from: rt.buffer + k, count: run)
            i += run
        }
        if count > n { (out + n).update(repeating: 0, count: count - n) }
        return rt.writeIndex.pointee - start <= Self.capacity
    }
}

extension SpectrumRing {
    /// Appends `samples` through the IO thread's write path (tests).
    @_spi(Testing)
    public func writeForTesting(_ samples: [Float]) {
        var copy = samples
        copy.withUnsafeMutableBufferPointer { b in
            var ch = EQChannelPointer(base: b.baseAddress!, stride: 1)
            withUnsafeMutablePointer(to: &ch) { rt.write($0, count: 1, frames: b.count) }
        }
    }
}

/// The ring as the IO thread sees it: raw pointers only (no class access, no ARC).
struct SpectrumRingRT {
    let buffer: UnsafeMutablePointer<Float>
    let mask: Int
    let writeIndex: UnsafeMutablePointer<Int>
    let wantedUntil: UnsafeMutablePointer<UInt64>

    /// A reader polled recently (IO thread; one racy word load).
    @inline(__always)
    func wanted(now: UInt64) -> Bool { now < wantedUntil.pointee }

    /// Appends the mean of `count` channels (`frames` each) to the ring (IO thread; plain stores, index last).
    @inline(__always)
    func write(_ channels: UnsafeMutablePointer<EQChannelPointer>, count: Int, frames: Int) {
        guard count > 0, frames > 0 else { return }
        let w = writeIndex.pointee
        let scale = 1 / Float(count)
        for i in 0..<frames {
            var s: Float = 0
            for c in 0..<count { let p = channels[c]; s += p.base[i * p.stride] }
            buffer[(w &+ i) & mask] = s * scale
        }
        writeIndex.pointee = w &+ frames
    }
}

/// Fractional-octave band analysis of the newest window of a `SpectrumRing` (or of a sample buffer, for tests).
///
/// Two Hann-windowed real FFTs over the newest samples: a short one (`fftSize(for:)`: 8192 at 44.1/48 kHz ≈ 170 ms,
/// doubled per doubling of the rate) for bands from `crossoverHz` up, and a 2× longer one (≤ 32768, ≈ 340 ms) for the
/// bass, so a 1/6-octave band at 100 Hz spans ~4 bins: a sine's main lobe fits its band from about 100 Hz up and
/// spreads into the neighbouring bands below that, traded for a display that follows the low end twice as fast as a
/// 4× window would (bass still reacts more slowly than the rest, as on any RTA). Power per FFT bin is spread over the bin's width (k ± ½ bin) and summed into each band by overlap,
/// so bands narrower than a bin (the lowest ones) get their share instead of nothing. Scaling: one-sided power ·
/// 4 / (N · Σw²), so a sine of amplitude A reads 20·log10(A) dB in its band and broadband noise reads its in-band
/// mean square ×2 (sine-referenced dBFS). Buffers are allocated per FFT size and reused; analysis runs on the caller's
/// thread under a lock.
public final class SpectrumAnalyzer: @unchecked Sendable {
    /// Bands centred below this use the long FFT.
    public static let crossoverHz = 300.0
    /// Longest FFT used for the bass.
    public static let maxFFTSize = 32_768

    private let lock = NSLock()
    private var short = FFTStage()
    private var long = FFTStage()
    /// Newest samples (long-window length); the short FFT reads its tail.
    private var history: [Float] = []
    private var bandCache: (bands: Int, rate: Double, short: Int, long: Int, centres: [Double], weights: [(longFFT: Bool, bins: [(bin: Int, w: Float)])])?

    public init() {}

    /// Short FFT length at `sampleRate`: ≈ 170 ms, a power of two, 4096…32768.
    public static func fftSize(for sampleRate: Double) -> Int {
        let target = max(4096, min(32_768, sampleRate * 0.17))
        var n = 4096
        while Double(n) * 1.5 < target { n <<= 1 }
        return n
    }

    /// Long (bass) FFT length at `sampleRate`.
    public static func bassFFTSize(for sampleRate: Double) -> Int { min(maxFFTSize, 2 * fftSize(for: sampleRate)) }

    /// Analyses the newest window of `ring` (arming it for the next polls). nil when the window is lost to an overrun.
    public func analyze(ring: SpectrumRing, sampleRate: Double, bandsPerOctave: Int) -> SpectrumSnapshot? {
        lock.withLock {
            ring.arm()
            prepare(sampleRate: sampleRate)
            let n = history.count
            let ok = history.withUnsafeMutableBufferPointer { ring.copyLatest(into: $0.baseAddress!, count: n) }
            guard ok else { return nil }
            return analyzeHistory(sampleRate: sampleRate, bandsPerOctave: bandsPerOctave)
        }
    }

    /// Analyses the newest samples of `samples` (zero-padded in front when shorter than the long window).
    public func analyze(samples: [Float], sampleRate: Double, bandsPerOctave: Int) -> SpectrumSnapshot {
        lock.withLock {
            prepare(sampleRate: sampleRate)
            let size = history.count, n = min(size, samples.count)
            for i in 0..<size { history[i] = 0 }
            for i in 0..<n { history[size - n + i] = samples[samples.count - n + i] }
            return analyzeHistory(sampleRate: sampleRate, bandsPerOctave: bandsPerOctave)
        }
    }

    /// Band power (linear, sine-referenced) of the newest window, for callers that average several windows (tests).
    public func bandPowers(samples: [Float], sampleRate: Double, bandsPerOctave: Int) -> (centres: [Double], power: [Double]) {
        let s = analyze(samples: samples, sampleRate: sampleRate, bandsPerOctave: bandsPerOctave)
        return (s.frequencies, s.levelsDB.map { $0 <= SpectrumSnapshot.floorDB ? 0 : pow(10, $0 / 10) })
    }

    private func prepare(sampleRate: Double) {
        let ns = Self.fftSize(for: sampleRate), nl = Self.bassFFTSize(for: sampleRate)
        if short.size != ns { short.prepare(size: ns); bandCache = nil }
        if long.size != nl { long.prepare(size: nl); bandCache = nil }
        if history.count != nl { history = [Float](repeating: 0, count: nl) }
    }

    private func analyzeHistory(sampleRate: Double, bandsPerOctave: Int) -> SpectrumSnapshot {
        let (centres, weights) = bands(bandsPerOctave: bandsPerOctave, sampleRate: sampleRate)
        history.withUnsafeBufferPointer { h in
            long.run(h.baseAddress!)
            short.run(h.baseAddress! + (h.count - short.size))
        }
        var levels = [Double](repeating: SpectrumSnapshot.floorDB, count: centres.count)
        for (b, band) in weights.enumerated() {
            let power = band.longFFT ? long.power : short.power
            var p: Float = 0
            for (k, w) in band.bins { p += power[k] * w }
            if p > 0 { levels[b] = max(SpectrumSnapshot.floorDB, 10 * log10(Double(p))) }
        }
        return SpectrumSnapshot(frequencies: centres, levelsDB: levels, bandsPerOctave: bandsPerOctave, sampleRate: sampleRate)
    }

    /// Band centres and, per band, which FFT it uses and the bins it overlaps (with the overlapping fraction of each).
    private func bands(bandsPerOctave b: Int, sampleRate: Double) -> ([Double], [(longFFT: Bool, bins: [(bin: Int, w: Float)])]) {
        if let c = bandCache, c.bands == b, c.rate == sampleRate, c.short == short.size, c.long == long.size {
            return (c.centres, c.weights)
        }
        let centres = SpectrumSnapshot.bandCentres(bandsPerOctave: b)
        let edge = pow(2, 0.5 / Double(max(1, b)))
        let weights: [(longFFT: Bool, bins: [(bin: Int, w: Float)])] = centres.map { fc in
            let useLong = fc < Self.crossoverHz
            let size = useLong ? long.size : short.size
            let df = sampleRate / Double(size), half = size / 2
            let lo = fc / edge, hi = min(fc * edge, sampleRate / 2)
            guard hi > lo else { return (useLong, []) }
            let k0 = max(1, Int((lo / df - 0.5).rounded(.down))), k1 = min(half - 1, Int((hi / df + 0.5).rounded(.up)))
            guard k1 >= k0 else { return (useLong, []) }
            let bins: [(bin: Int, w: Float)] = (k0...k1).compactMap { k in
                let a = (Double(k) - 0.5) * df, z = (Double(k) + 0.5) * df
                let overlap = min(z, hi) - max(a, lo)
                return overlap > 0 ? (k, Float(overlap / df)) : nil
            }
            return (useLong, bins)
        }
        bandCache = (b, sampleRate, short.size, long.size, centres, weights)
        return (centres, weights)
    }
}

/// One windowed real FFT with its preallocated buffers (reader side).
private struct FFTStage {
    private(set) var size = 0
    private var log2n: vDSP_Length = 0
    private var setup: FFTSetupHolder?
    private var window: [Float] = []
    private var windowPower: Float = 1
    private var frame: [Float] = []
    private var re: [Float] = []
    private var im: [Float] = []
    /// Sine-referenced one-sided power per bin (bin 0 = 0) after `run`.
    private(set) var power: [Float] = []

    mutating func prepare(size n: Int) {
        size = n
        log2n = vDSP_Length(log2(Double(n)).rounded())
        setup = FFTSetupHolder(log2n: log2n)
        window = [Float](repeating: 0, count: n)
        vDSP_hann_window(&window, vDSP_Length(n), Int32(vDSP_HANN_DENORM))
        var sumSq: Float = 0
        vDSP_svesq(window, 1, &sumSq, vDSP_Length(n))
        windowPower = sumSq
        frame = [Float](repeating: 0, count: n)
        re = [Float](repeating: 0, count: n / 2)
        im = [Float](repeating: 0, count: n / 2)
        power = [Float](repeating: 0, count: n / 2)
    }

    /// Windows `size` samples from `samples` and fills `power`.
    mutating func run(_ samples: UnsafePointer<Float>) {
        let n = size, half = n / 2
        guard n > 0, let setup = setup?.setup else { return }
        frame.withUnsafeMutableBufferPointer { f in
            vDSP_vmul(samples, 1, window, 1, f.baseAddress!, 1, vDSP_Length(n))
        }
        let l2 = log2n
        re.withUnsafeMutableBufferPointer { rp in
            im.withUnsafeMutableBufferPointer { ip in
                var split = DSPSplitComplex(realp: rp.baseAddress!, imagp: ip.baseAddress!)
                frame.withUnsafeBufferPointer { fp in
                    fp.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: half) {
                        vDSP_ctoz($0, 2, &split, 1, vDSP_Length(half))
                    }
                }
                vDSP_fft_zrip(setup, &split, 1, l2, FFTDirection(kFFTDirection_Forward))
                // zrip returns 2× the DFT; bin 0 packs DC (real) and Nyquist (imag) — both dropped below.
                power.withUnsafeMutableBufferPointer { p in
                    vDSP_zvmags(&split, 1, p.baseAddress!, 1, vDSP_Length(half))
                    p[0] = 0
                    // |X|² = mags / 4; one-sided sine-referenced scaling 4 / (N Σw²)  →  mags / (N Σw²).
                    var scale = 1 / (Float(n) * windowPower)
                    vDSP_vsmul(p.baseAddress!, 1, &scale, p.baseAddress!, 1, vDSP_Length(half))
                }
            }
        }
    }
}

/// Owns a vDSP FFT setup.
private final class FFTSetupHolder {
    let setup: FFTSetup
    init?(log2n: vDSP_Length) {
        guard let s = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2)) else { return nil }
        setup = s
    }
    deinit { vDSP_destroy_fftsetup(setup) }
}
