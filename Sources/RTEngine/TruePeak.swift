import Accelerate
import Foundation

// True peak of the corrected output (T76): ITU-R BS.1770-4 Annex 2. The IO thread oversamples each written channel
// with the Annex's 48-tap polyphase interpolation filter (4 phases × 12 taps) and keeps the largest absolute value of
// the interpolated and original samples, with the same 300 ms peak-decay ballistics as the sample-peak meter. Below
// 88.2 kHz it computes all four phases (4×); from 88.2 kHz only the half-sample phase (2×), and from 176.4 kHz none
// (sample peak), as Annex 2 allows for higher rates where inter-sample overs are smaller. The 0.5 dB tolerance of the
// method (BS.1770-4) applies: the reading can be a few tenths of a dB under the true analog peak, never far over it.
//
// Realtime safety: preallocated per-channel history (the last 11 samples) and scratch, vDSP on raw pointers, no
// allocation, locks or ARC. Cost ≈ 48 multiply-adds per sample per channel at 4× (12 at 2×), and only for blocks that
// could raise the meter: an interpolated value never exceeds `interpolationBound` × the loudest sample it is made from.

public enum TruePeak {
    /// BS.1770-4 Annex 2 interpolation filter, phase-major: `coefficients[p][k]`.
    public static let coefficients: [[Float]] = [
        [0.0017089843750, 0.0109863281250, -0.0196533203125, 0.0332031250000, -0.0594482421875, 0.1373291015625,
         0.9721679687500, -0.1022949218750, 0.0476074218750, -0.0266113281250, 0.0148925781250, -0.0083007812500],
        [-0.0291748046875, 0.0292968750000, -0.0517578125000, 0.0891113281250, -0.1665039062500, 0.4650878906250,
         0.7797851562500, -0.2003173828125, 0.1015625000000, -0.0582275390625, 0.0330810546875, -0.0189208984375],
        [-0.0189208984375, 0.0330810546875, -0.0582275390625, 0.1015625000000, -0.2003173828125, 0.7797851562500,
         0.4650878906250, -0.1665039062500, 0.0891113281250, -0.0517578125000, 0.0292968750000, -0.0291748046875],
        [-0.0083007812500, 0.0148925781250, -0.0266113281250, 0.0476074218750, -0.1022949218750, 0.9721679687500,
         0.1373291015625, -0.0594482421875, 0.0332031250000, -0.0196533203125, 0.0109863281250, 0.0017089843750],
    ]
    static let taps = 12
    /// Largest possible |interpolated| ÷ loudest input sample: the largest Σ|coefficient| of a phase (≈ 2.02), rounded up
    /// for the filter's own rounding.
    static let interpolationBound: Float = 1.0001 * (coefficients.map { $0.reduce(0) { $0 + abs($1) } }.max() ?? 0)

    /// Interpolation phases computed at `sampleRate`: 4 below 88.2 kHz, 1 (half-sample, i.e. 2×) below 176.4 kHz,
    /// 0 above (sample peak only).
    public static func phases(sampleRate: Double) -> Int {
        sampleRate < 88_200 ? 4 : sampleRate < 176_400 ? 1 : 0
    }

    /// True peak (linear) of a finished planar signal (offline; tests and tools).
    public static func peak(_ channels: [[Float]], sampleRate: Double) -> Float {
        let n = channels.map(\.count).min() ?? 0
        guard n > 0 else { return 0 }
        let tp = TruePeakState(channels: channels.count, sampleRate: sampleRate)
        var result: Float = 0
        let ptrs = UnsafeMutablePointer<EQChannelPointer>.allocate(capacity: channels.count)
        let planar = UnsafeMutablePointer<Float>.allocate(capacity: channels.count * n)
        defer { ptrs.deallocate(); planar.deallocate() }
        for c in channels.indices {
            channels[c].withUnsafeBufferPointer { (planar + c * n).initialize(from: $0.baseAddress!, count: n) }
            ptrs[c] = EQChannelPointer(base: planar + c * n, stride: 1)
        }
        let out = UnsafeMutablePointer<Float>.allocate(capacity: channels.count)
        out.initialize(repeating: 0, count: channels.count)
        defer { out.deallocate() }
        tp.rt.process(ptrs, count: channels.count, frames: n, into: out)
        for c in channels.indices { result = max(result, out[c]) }
        return result
    }
}

/// Preallocated true-peak state for one stream (owner of the IO view `rt`).
final class TruePeakState {
    let rt: TruePeakRT

    init(channels: Int, sampleRate: Double) {
        let nc = max(1, channels), past = TruePeak.taps - 1
        let hist = UnsafeMutablePointer<Float>.allocate(capacity: nc * past)
        hist.initialize(repeating: 0, count: nc * past)
        let ph = UnsafeMutablePointer<Int>.allocate(capacity: 1)
        ph.initialize(to: TruePeak.phases(sampleRate: sampleRate))
        let filters = UnsafeMutablePointer<Float>.allocate(capacity: 4 * TruePeak.taps)
        for (p, phase) in TruePeak.coefficients.enumerated() {
            for (k, v) in phase.reversed().enumerated() { (filters + p * TruePeak.taps + k).initialize(to: v) }
        }
        let line = UnsafeMutablePointer<Float>.allocate(capacity: past + 2 * TruePeakRT.chunk)
        line.initialize(repeating: 0, count: past + 2 * TruePeakRT.chunk)
        rt = TruePeakRT(history: hist, channels: nc, phases: ph, filters: filters, line: line,
                        bound: TruePeak.interpolationBound)
    }

    deinit { rt.history.deallocate(); rt.phases.deallocate(); rt.filters.deallocate(); rt.line.deallocate() }

    /// Call with the stream stopped.
    func setSampleRate(_ r: Double) {
        rt.phases.pointee = TruePeak.phases(sampleRate: r)
        rt.history.update(repeating: 0, count: rt.channels * (TruePeak.taps - 1))
    }
}

/// The IO thread's view: raw pointers only.
struct TruePeakRT {
    /// Frames filtered at a time.
    static let chunk = 256
    /// Per channel the last 11 input samples, oldest first.
    let history: UnsafeMutablePointer<Float>
    let channels: Int
    let phases: UnsafeMutablePointer<Int>
    /// The four phases' taps, each time-reversed (the order `vDSP_conv` reads them in).
    let filters: UnsafeMutablePointer<Float>
    /// Scratch: history + one chunk of input, then one chunk of filter output.
    let line: UnsafeMutablePointer<Float>
    /// `TruePeak.interpolationBound`.
    let bound: Float

    /// Raises each `out[channel]` (channels < min(count, channels)) to that channel's true peak (linear) over `frames`.
    /// The value on entry is a floor: a meter passes its held level, and blocks that cannot exceed it are not
    /// interpolated. Chunks holding a non-finite sample are ignored.
    @inline(__always)
    func process(_ chans: UnsafeMutablePointer<EQChannelPointer>, count: Int, frames: Int,
                 into out: UnsafeMutablePointer<Float>) {
        let past = TruePeak.taps - 1
        let mode = phases.pointee
        let fresh = line + past, y = fresh + Self.chunk
        for c in 0..<min(count, channels) {
            let p = chans[c], h = history + c * past
            var pk = out[c]
            line.update(from: h, count: past)
            var done = 0
            while done < frames {
                let n = min(Self.chunk, frames - done)
                let src = p.base + done * p.stride
                if p.stride == 1 { fresh.update(from: src, count: n) } else { for i in 0..<n { fresh[i] = src[i * p.stride] } }
                var sum: Float = 0, peak: Float = 0, reach: Float = 0
                vDSP_svemg(line, 1, &sum, vDSP_Length(past + n))
                if sum.isFinite {
                    vDSP_maxmgv(fresh, 1, &peak, vDSP_Length(n))
                    vDSP_maxmgv(line, 1, &reach, vDSP_Length(past))
                    pk = max(pk, peak)
                    if mode != 0, max(peak, reach) * bound > pk {
                        for phase in (mode == 4 ? 0 : 2)..<(mode == 4 ? 4 : 3) {
                            vDSP_conv(line, 1, filters + phase * TruePeak.taps, 1, y, 1, vDSP_Length(n), vDSP_Length(TruePeak.taps))
                            vDSP_maxmgv(y, 1, &peak, vDSP_Length(n))
                            pk = max(pk, peak)
                        }
                    }
                    for i in 0..<past { line[i] = line[n + i] }
                } else {
                    for i in 0..<past { let v = line[n + i]; line[i] = v.isFinite ? v : 0 }
                }
                done += n
            }
            h.update(from: line, count: past)
            out[c] = pk
        }
    }
}

/// The IO-side true-peak path on caller-owned buffers (cost measurements, tests).
@_spi(Testing)
public final class TruePeakProbe {
    private let state: TruePeakState
    private let out: UnsafeMutablePointer<Float>
    private let channels: Int

    public init(channels: Int, maxFrames: Int, sampleRate: Double) {
        self.channels = max(1, channels)
        state = TruePeakState(channels: channels, sampleRate: sampleRate)
        out = .allocate(capacity: self.channels); out.initialize(repeating: 0, count: self.channels)
    }

    deinit { out.deallocate() }

    /// Loudest channel's true peak (linear) of this slice.
    public func process(_ chans: UnsafeMutablePointer<EQChannelPointer>, count: Int, frames: Int) -> Float {
        out.update(repeating: 0, count: channels)
        state.rt.process(chans, count: count, frames: frames, into: out)
        var m: Float = 0
        for c in 0..<min(count, channels) { m = max(m, out[c]) }
        return m
    }
}
