import Foundation

// True peak of the corrected output (T76): ITU-R BS.1770-4 Annex 2. The IO thread oversamples each written channel
// with the Annex's 48-tap polyphase interpolation filter (4 phases × 12 taps) and keeps the largest absolute value of
// the interpolated and original samples, with the same 300 ms peak-decay ballistics as the sample-peak meter. Below
// 88.2 kHz it computes all four phases (4×); from 88.2 kHz only the half-sample phase (2×), and from 176.4 kHz none
// (sample peak), as Annex 2 allows for higher rates where inter-sample overs are smaller. The 0.5 dB tolerance of the
// method (BS.1770-4) applies: the reading can be a few tenths of a dB under the true analog peak, never far over it.
//
// Realtime safety: preallocated per-channel history (the last 12 samples), plain loads and stores, no allocation, locks
// or ARC. Cost ≈ 48 multiply-adds per sample per channel at 4× (12 at 2×).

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
        defer { out.deallocate() }
        tp.rt.process(ptrs, count: channels.count, frames: n, into: out)
        for c in channels.indices { result = max(result, out[c]) }
        return result
    }
}

/// Preallocated true-peak state for one stream (owner of the IO view `rt`).
final class TruePeakState {
    let rt: TruePeakRT

    init(channels: Int, maxFrames: Int = 0, sampleRate: Double) {
        let nc = max(1, channels)
        let hist = UnsafeMutablePointer<Float>.allocate(capacity: nc * TruePeak.taps)
        hist.initialize(repeating: 0, count: nc * TruePeak.taps)
        let ph = UnsafeMutablePointer<Int>.allocate(capacity: 1)
        ph.initialize(to: TruePeak.phases(sampleRate: sampleRate))
        rt = TruePeakRT(history: hist, channels: nc, phases: ph)
    }

    deinit { rt.history.deallocate(); rt.phases.deallocate() }

    /// Call with the stream stopped.
    func setSampleRate(_ r: Double) {
        rt.phases.pointee = TruePeak.phases(sampleRate: r)
        rt.history.update(repeating: 0, count: rt.channels * TruePeak.taps)
    }
}

/// The IO thread's view: raw pointers only. The filter runs on a sliding window of 12 locals (one load per sample)
/// with the Annex 2 coefficients as literals, so it is cheap in debug builds too.
struct TruePeakRT {
    /// Per channel the last 12 input samples, newest first.
    let history: UnsafeMutablePointer<Float>
    let channels: Int
    let phases: UnsafeMutablePointer<Int>

    /// Writes each channel's true peak (linear) over `frames` to `out[channel]` (channels < min(count, channels)).
    @inline(__always)
    func process(_ chans: UnsafeMutablePointer<EQChannelPointer>, count: Int, frames: Int,
                 into out: UnsafeMutablePointer<Float>) {
        let nc = min(count, channels)
        let mode = phases.pointee
        for c in 0..<nc {
            let p = chans[c], h = history + c * TruePeak.taps
            var x0 = h[0], x1 = h[1], x2 = h[2], x3 = h[3], x4 = h[4], x5 = h[5]
            var x6 = h[6], x7 = h[7], x8 = h[8], x9 = h[9], x10 = h[10], x11 = h[11]
            var src = p.base
            let st = p.stride
            var pk: Float = 0
            for _ in 0..<frames {
                x11 = x10; x10 = x9; x9 = x8; x8 = x7; x7 = x6; x6 = x5
                x5 = x4; x4 = x3; x3 = x2; x2 = x1; x1 = x0; x0 = src.pointee
                src += st
                var m = abs(x0)
                if mode == 4 {
                    let y0: Float = (0.001708984375 as Float) * x0 + (0.010986328125 as Float) * x1 + (-0.0196533203125 as Float) * x2
                        + (0.033203125 as Float) * x3 + (-0.0594482421875 as Float) * x4 + (0.1373291015625 as Float) * x5
                        + (0.97216796875 as Float) * x6 + (-0.102294921875 as Float) * x7 + (0.047607421875 as Float) * x8
                        + (-0.026611328125 as Float) * x9 + (0.014892578125 as Float) * x10 + (-0.00830078125 as Float) * x11
                    let y1: Float = (-0.0291748046875 as Float) * x0 + (0.029296875 as Float) * x1 + (-0.0517578125 as Float) * x2
                        + (0.089111328125 as Float) * x3 + (-0.16650390625 as Float) * x4 + (0.465087890625 as Float) * x5
                        + (0.77978515625 as Float) * x6 + (-0.2003173828125 as Float) * x7 + (0.1015625 as Float) * x8
                        + (-0.0582275390625 as Float) * x9 + (0.0330810546875 as Float) * x10 + (-0.0189208984375 as Float) * x11
                    let y2: Float = (-0.0189208984375 as Float) * x0 + (0.0330810546875 as Float) * x1 + (-0.0582275390625 as Float) * x2
                        + (0.1015625 as Float) * x3 + (-0.2003173828125 as Float) * x4 + (0.77978515625 as Float) * x5
                        + (0.465087890625 as Float) * x6 + (-0.16650390625 as Float) * x7 + (0.089111328125 as Float) * x8
                        + (-0.0517578125 as Float) * x9 + (0.029296875 as Float) * x10 + (-0.0291748046875 as Float) * x11
                    let y3: Float = (-0.00830078125 as Float) * x0 + (0.014892578125 as Float) * x1 + (-0.026611328125 as Float) * x2
                        + (0.047607421875 as Float) * x3 + (-0.102294921875 as Float) * x4 + (0.97216796875 as Float) * x5
                        + (0.1373291015625 as Float) * x6 + (-0.0594482421875 as Float) * x7 + (0.033203125 as Float) * x8
                        + (-0.0196533203125 as Float) * x9 + (0.010986328125 as Float) * x10 + (0.001708984375 as Float) * x11
                    m = max(m, max(max(abs(y0), abs(y1)), max(abs(y2), abs(y3))))
                } else if mode == 1 {
                    let y2: Float = (-0.0189208984375 as Float) * x0 + (0.0330810546875 as Float) * x1 + (-0.0582275390625 as Float) * x2
                        + (0.1015625 as Float) * x3 + (-0.2003173828125 as Float) * x4 + (0.77978515625 as Float) * x5
                        + (0.465087890625 as Float) * x6 + (-0.16650390625 as Float) * x7 + (0.089111328125 as Float) * x8
                        + (-0.0517578125 as Float) * x9 + (0.029296875 as Float) * x10 + (-0.0291748046875 as Float) * x11
                    m = max(m, abs(y2))
                }
                if m > pk { pk = m }
            }
            h[0] = x0; h[1] = x1; h[2] = x2; h[3] = x3; h[4] = x4; h[5] = x5
            h[6] = x6; h[7] = x7; h[8] = x8; h[9] = x9; h[10] = x10; h[11] = x11
            out[c] = pk.isFinite ? pk : 0
            if !(x0.isFinite && x11.isFinite) { h.update(repeating: 0, count: TruePeak.taps) }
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
        state = TruePeakState(channels: channels, maxFrames: maxFrames, sampleRate: sampleRate)
        out = .allocate(capacity: self.channels); out.initialize(repeating: 0, count: self.channels)
    }

    deinit { out.deallocate() }

    /// Loudest channel's true peak (linear) of this slice.
    public func process(_ chans: UnsafeMutablePointer<EQChannelPointer>, count: Int, frames: Int) -> Float {
        state.rt.process(chans, count: count, frames: frames, into: out)
        var m: Float = 0
        for c in 0..<min(count, channels) { m = max(m, out[c]) }
        return m
    }
}
