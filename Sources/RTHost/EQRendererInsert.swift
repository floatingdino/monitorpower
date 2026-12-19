import Accelerate
import Foundation
import RTEngine
import RTProfile

/// Runs an RTEngine ``EQRenderer`` (biquads + preamp + zero-latency safety limiter) as an ``AudioInsert``, in place.
/// The sidetone uses it for gain, high-pass and the limiter; the passthrough can use it for a profile EQ.
public final class EQRendererInsert: AudioInsert, @unchecked Sendable {
    public let renderer: EQRenderer
    private let rendererRef: Unmanaged<EQRenderer>

    public init(renderer: EQRenderer) {
        self.renderer = renderer
        rendererRef = Unmanaged.passUnretained(renderer)
    }

    public func prepare(format: InsertFormat, maxFrames: Int) throws {
        try renderer.setSampleRate(format.sampleRate)
    }

    public func process(_ channels: UnsafePointer<EQChannelPointer>, channelCount: Int, frameCount: Int) {
        rendererRef._withUnsafeGuaranteedRef {
            $0.process(inputs: channels, inputCount: channelCount, outputs: channels, outputCount: channelCount,
                       frameCount: frameCount)
        }
    }

    public var latencyFrames: Int { renderer.latencyFrames }

    public func reset() { renderer.reset() }

    public func makeRenderCallback() -> InsertRenderCallback {
        InsertRenderCallback(context: Unmanaged.passUnretained(renderer).toOpaque(), function: { ctx, ch, n, f in
            let p = ch.assumingMemoryBound(to: EQChannelPointer.self)
            Unmanaged<EQRenderer>.fromOpaque(ctx)._withUnsafeGuaranteedRef {
                $0.process(inputs: p, inputCount: n, outputs: p, outputCount: n, frameCount: f)
            }
        }, owner: renderer)
    }
}

/// Lock-free per-channel level meters. The audio thread writes word-sized values; readers may see a value one
/// cycle stale, never torn. ``read()`` returns peak-hold since the previous read plus the last cycle's RMS.
public final class LevelMeters: @unchecked Sendable {
    public struct Level: Sendable, Equatable {
        /// Highest |sample| since the previous ``LevelMeters/read()``, in dBFS (−∞ → −200).
        public var peakDB: Double
        /// RMS of the most recent cycle, dBFS.
        public var rmsDB: Double
    }

    public let channelCount: Int
    private let peakHold: UnsafeMutablePointer<Float>
    private let rms: UnsafeMutablePointer<Float>

    public init(channels: Int) {
        channelCount = max(1, channels)
        peakHold = .allocate(capacity: channelCount); peakHold.initialize(repeating: 0, count: channelCount)
        rms = .allocate(capacity: channelCount); rms.initialize(repeating: 0, count: channelCount)
    }

    deinit { peakHold.deallocate(); rms.deallocate() }

    /// Audio thread: account `frames` samples of channel `c`.
    @inline(__always)
    func accumulate(channel c: Int, _ p: EQChannelPointer, frames: Int) {
        guard c < channelCount, frames > 0 else { return }
        var pk: Float = 0, sum: Float = 0
        let n = vDSP_Length(frames), st = vDSP_Stride(p.stride)
        vDSP_maxmgv(p.base, st, &pk, n)
        vDSP_svesq(p.base, st, &sum, n)
        if pk > peakHold[c] { peakHold[c] = pk }
        rms[c] = (sum / Float(frames)).squareRoot()
    }

    /// Audio thread: mark silence (e.g. muted).
    @inline(__always)
    func silence(channel c: Int) { if c < channelCount { rms[c] = 0 } }

    /// Snapshot and reset peak-hold.
    public func read() -> [Level] {
        (0..<channelCount).map { c in
            let p = peakHold[c]; peakHold[c] = 0
            return Level(peakDB: Self.db(p), rmsDB: Self.db(rms[c]))
        }
    }

    static func db(_ v: Float) -> Double { v > 0 ? 20 * log10(Double(v)) : -200 }
}
