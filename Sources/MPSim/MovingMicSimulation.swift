import Foundation
import MPCore

/// A microphone moving slowly through a room (T38), for testing moving-mic measurements offline.
///
/// The room is sampled at `anchorCount` positions (``SimulatedSystem/atPosition(_:variation:)``: index 0 is the base
/// system, the others have perturbed modes, reflections and tails). The mic travels around the anchors in a loop, one
/// lap every `lapSeconds`, cross-fading between neighbouring anchors with a raised-cosine weight — so the "recorded"
/// signal at time t is Σₖ wₖ(t)·yₖ(t), with yₖ the playback rendered through anchor k.
///
/// The exact spatial average a moving-mic estimator should converge to is ``spatialAverage(on:sampleRate:from:to:)``:
/// the time average of |Σₖ wₖ(t)·Hₖ(f)|² over the capture. Background noise and mic self-noise (from the base system)
/// are added once after the mix, seeded per call so consecutive segments get independent noise; clipping follows the
/// base interface.
public struct MovingMicSimulation: Sendable {
    /// The room at the starting position (its noise, mic and interface apply to the whole capture).
    public var system: SimulatedSystem
    /// Number of positions the path visits (≥ 1).
    public var anchorCount: Int
    /// How much the positions differ (``SimulatedSystem/atPosition(_:variation:)``).
    public var variation: Double
    /// Time for one loop past every anchor, seconds.
    public var lapSeconds: Double

    public init(system: SimulatedSystem, anchorCount: Int = 6, variation: Double = 1, lapSeconds: Double = 12) {
        precondition(anchorCount >= 1 && lapSeconds > 0, "invalid moving-mic path")
        self.system = system
        self.anchorCount = anchorCount
        self.variation = variation
        self.lapSeconds = lapSeconds
    }

    /// The anchor systems (noise-free, non-clipping: noise and clipping are applied after the mix).
    public var anchors: [SimulatedSystem] {
        (0..<anchorCount).map { i in
            var s = system.atPosition(i, variation: variation)
            s.interface.noise = nil
            s.interface.clips = false
            s.microphone.selfNoiseDBFS = nil
            return s
        }
    }

    /// Mixing weight of each anchor at time `t` (seconds since the start of the capture); they sum to 1.
    public func weights(at t: Double) -> [Double] {
        var w = [Double](repeating: 0, count: anchorCount)
        guard anchorCount > 1 else { w[0] = 1; return w }
        let k = Double(anchorCount)
        var p = (t / lapSeconds * k).truncatingRemainder(dividingBy: k)
        if p < 0 { p += k }
        let i = Int(p.rounded(.down)) % anchorCount
        let a = p - p.rounded(.down)
        let s = 0.5 - 0.5 * cos(Double.pi * a)
        w[i] += 1 - s
        w[(i + 1) % anchorCount] += s
        return w
    }

    /// "Records" `playback` played from `startTime` seconds into the capture (each call is a fresh play+record: the
    /// room starts from silence, as a real segment does). Same length as `playback`.
    public func process(_ playback: [Float], sampleRate fs: Double, startTime: Double) -> [Float] {
        let count = playback.count
        guard count > 0 else { return [] }
        let x = playback.map(Double.init)
        let renders = anchors.map { $0.process(x, sampleRate: fs) }
        var y = [Double](repeating: 0, count: count)
        // Weights change slowly: evaluate every 64 samples and interpolate linearly.
        let step = 64
        var w0 = weights(at: startTime)
        var i = 0
        while i < count {
            let n = min(step, count - i)
            let w1 = weights(at: startTime + Double(i + n) / fs)
            for j in 0..<n {
                let a = Double(j) / Double(n)
                var v = 0.0
                for k in 0..<anchorCount { v += ((1 - a) * w0[k] + a * w1[k]) * renders[k][i + j] }
                y[i + j] = v
            }
            w0 = w1
            i += n
        }
        let segmentSeed = SimRNG.mix(system.seed, 0x3070_0000 &+ UInt64(max(0, (startTime * 1000).rounded())))
        if let n = system.microphone.selfNoiseDBFS {
            var nz = SimDSP.noise(count: count, colour: .white, levelDBFS: n, seed: SimRNG.mix(segmentSeed, 1))
            SimDSP.scale(&nz, by: SimDSP.dbToLinear(system.interface.inputGainDB))
            SimDSP.add(&y, nz)
        }
        if let n = system.interface.noise {
            SimDSP.add(&y, SimDSP.noise(count: count, colour: n.colour, levelDBFS: n.levelDBFS, seed: SimRNG.mix(segmentSeed, 2)))
        }
        if system.interface.clips { for i in 0..<count { y[i] = min(1, max(-1, y[i])) } }
        return y.map { Float($0) }
    }

    /// Background noise only (nothing playing) for `count` samples, as a pre-roll records it.
    public func backgroundNoise(count: Int, sampleRate fs: Double, startTime: Double = -1) -> [Float] {
        process([Float](repeating: 0, count: count), sampleRate: fs, startTime: max(0, startTime) + 1e6)
    }

    /// The exact spatial average the moving mic samples between `t0` and `t1` seconds: the time average of
    /// |Σₖ wₖ(t)·Hₖ(f)|² (whole linear chain, reverberant tail and mic colouration included), as dB.
    public func spatialAverage(on frequencies: [Double], sampleRate fs: Double, from t0: Double, to t1: Double,
                               components: ResponseComponents = .all, steps: Int = 400) -> FrequencyResponse {
        let hs = anchors.map { a -> [Complex] in
            let r = a.trueResponse(on: frequencies, sampleRate: fs, components: components)
            return zip(r.magnitudeDB, r.phaseDeg ?? frequencies.map { _ in 0 }).map { m, p in
                let g = pow(10, m / 20), ph = p * Double.pi / 180
                return Complex(re: g * cos(ph), im: g * sin(ph))
            }
        }
        var power = [Double](repeating: 0, count: frequencies.count)
        let n = max(1, steps)
        for s in 0..<n {
            let t = t0 + (t1 - t0) * (Double(s) + 0.5) / Double(n)
            let w = weights(at: t)
            for i in frequencies.indices {
                var re = 0.0, im = 0.0
                for k in 0..<anchorCount where w[k] != 0 { re += w[k] * hs[k][i].re; im += w[k] * hs[k][i].im }
                power[i] += re * re + im * im
            }
        }
        return FrequencyResponse(frequencies: frequencies, magnitudeDB: power.map { 10 * log10(max($0 / Double(n), 1e-300)) })
    }

    /// Plain power average of the anchors' responses (what stepped positions at the anchors would average to).
    public func anchorPowerAverage(on frequencies: [Double], sampleRate fs: Double,
                                   components: ResponseComponents = .all) -> FrequencyResponse {
        var power = [Double](repeating: 0, count: frequencies.count)
        for a in anchors {
            let r = a.trueResponse(on: frequencies, sampleRate: fs, components: components)
            for i in frequencies.indices { power[i] += pow(10, r.magnitudeDB[i] / 10) }
        }
        return FrequencyResponse(frequencies: frequencies,
                                 magnitudeDB: power.map { 10 * log10(max($0 / Double(anchorCount), 1e-300)) })
    }
}
