import Foundation
import MPCore

// Seed tags for independent random streams.
private enum StreamTag {
    static let tail: UInt64 = 0x7A11
    static let micNoise: UInt64 = 0x31C0
    static let interfaceNoise: UInt64 = 0x1F0E
}

extension SimulatedSystem {
    // MARK: Component realisations (shared by process and trueResponse)

    /// Speaker linear sections at `sampleRate`.
    func speakerSections(sampleRate: Double) -> [Biquad] {
        loudspeaker.linearFilters.filter(\.enabled).map { Biquad(filter: $0, sampleRate: sampleRate) }
    }

    /// Room-mode sections at `sampleRate` (0 dB modes skipped).
    func modeSections(sampleRate: Double) -> [Biquad] {
        room.modes.filter { $0.gainDB != 0 }.map { Biquad(filter: $0.filter, sampleRate: sampleRate) }
    }

    /// Room FIR: direct sound (δ at 0) + reflections + tail, as enabled. Returns `[1]` when
    /// nothing is enabled.
    func roomFIR(sampleRate fs: Double, reflections includeReflections: Bool = true,
                 tail includeTail: Bool = true) -> [Double] {
        var h: [Double] = [1]
        func addAt(_ i: Int, _ v: Double) {
            if i >= h.count { h.append(contentsOf: [Double](repeating: 0, count: i + 1 - h.count)) }
            h[i] += v
        }
        if includeReflections {
            for r in room.reflections where r.gain != 0 {
                let d = max(0, Int((r.delayMs / 1000 * fs).rounded()))
                if let fc = r.absorptionCutoffHz, fc > 0, fc < fs / 2 {
                    // One-pole low-pass y[n] = (1−a)x[n] + a·y[n−1], IR (1−a)aⁿ, truncated at 1e-9.
                    let a = exp(-2 * Double.pi * fc / fs)
                    var v = (1 - a) * r.gain
                    var n = 0
                    while abs(v) > 1e-9 * abs(r.gain) && n < Int(fs) {
                        addAt(d + n, v); v *= a; n += 1
                    }
                } else {
                    addAt(d, r.gain)
                }
            }
        }
        if includeTail, let t = room.tail, t.rt60 > 0 {
            let start = max(1, Int((t.predelayMs / 1000 * fs).rounded()))
            let len = max(1, Int((t.rt60 * fs).rounded()))
            let fade = max(1, Int((t.fadeInMs / 1000 * fs).rounded()))
            var rng = SimRNG(seed: SimRNG.mix(seed, StreamTag.tail))
            var tail = rng.gaussianArray(count: len)
            let decay = 3 * log(10.0) / (t.rt60 * fs)  // amplitude: −60 dB after rt60
            for i in 0..<len {
                var w = exp(-decay * Double(i))
                if i < fade { w *= 0.5 - 0.5 * cos(Double.pi * Double(i) / Double(fade)) }
                tail[i] *= w
            }
            let energy = tail.reduce(0) { $0 + $1 * $1 }
            if energy > 0 { SimDSP.scale(&tail, by: (pow(10, t.levelDB / 10) / energy).squareRoot()) }
            for i in 0..<len { addAt(start + i, tail[i]) }
        }
        return h
    }

    /// Minimum-phase FIR realising the mic colouration, or nil for a flat mic.
    func micFIR(sampleRate fs: Double) -> [Double]? {
        guard let c = microphone.colouration, !c.frequencies.isEmpty,
              c.magnitudeDB.contains(where: { $0 != 0 }) else { return nil }
        let size = FFT.nextPowerOfTwo(max(1024, Int(fs / 6)))
        return SimDSP.minimumPhaseFIR(magnitude: c, sampleRate: fs, fftSize: size)
    }

    // MARK: Processing

    /// Passes `playback` through the whole chain and returns the "recorded" signal (same length as
    /// `playback`; content delayed past the end is lost, as in a real capture of that length).
    ///
    /// Chain: speaker filters → nonlinearity → speaker sensitivity → room modes → [direct +
    /// reflections + tail] ⊛ mic colouration → mic sensitivity → latency / clock offset →
    /// mic self-noise → input gain → background noise → clip at ±1.
    public func process(_ playback: [Float], sampleRate: Double) -> [Float] {
        render(playback.map(Double.init), sampleRate: sampleRate).map { Float($0) }
    }

    /// Like ``process(_:sampleRate:)`` with a correction EQ (`correction` + `preampDB`) inserted
    /// before the loudspeaker. The correction runs through MPCore's realtime `BiquadProcessor`,
    /// i.e. the same code path as the live engine.
    public func process(_ playback: [Float], sampleRate: Double, through correction: [PEQFilter],
                        preampDB: Double = 0) -> [Float] {
        let proc = BiquadProcessor(channelCount: 1, filters: correction, preampDB: preampDB, sampleRate: sampleRate)
        return process(playback, sampleRate: sampleRate) { buf in
            var ch = [buf]
            proc.process(&ch)
            buf = ch[0]
        }
    }

    /// Like ``process(_:sampleRate:)`` with an arbitrary pre-filter applied (in place) to the
    /// playback signal before the loudspeaker, e.g. an FIR correction or a custom processor.
    public func process(_ playback: [Float], sampleRate: Double, preFilter: (inout [Float]) -> Void) -> [Float] {
        var x = playback
        preFilter(&x)
        precondition(x.count == playback.count, "preFilter must not change the buffer length")
        return process(x, sampleRate: sampleRate)
    }

    /// Double-precision variant of ``process(_:sampleRate:)`` (output is still clipped if the
    /// interface clips).
    public func process(_ playback: [Double], sampleRate: Double) -> [Double] {
        render(playback, sampleRate: sampleRate)
    }

    private func render(_ input: [Double], sampleRate fs: Double) -> [Double] {
        precondition(fs > 0, "sampleRate must be > 0")
        let count = input.count
        guard count > 0 else { return [] }
        var x = input

        // Loudspeaker.
        SimDSP.runCascade(&x, sections: speakerSections(sampleRate: fs))
        if let nl = loudspeaker.nonlinearity, nl.secondHarmonicPercent != 0 || nl.thirdHarmonicPercent != 0 {
            let a2 = nl.a2, a3 = nl.a3
            for i in 0..<count { let v = x[i]; x[i] = v + a2 * v * v + a3 * v * v * v }
        }
        SimDSP.scale(&x, by: SimDSP.dbToLinear(loudspeaker.sensitivityDB))

        // Room modes (IIR), then direct/reflections/tail and mic colouration (one FFT convolution).
        SimDSP.runCascade(&x, sections: modeSections(sampleRate: fs))
        var firs: [[Double]] = []
        let rfir = roomFIR(sampleRate: fs)
        if rfir != [1] { firs.append(rfir) }
        if let m = micFIR(sampleRate: fs) { firs.append(m) }
        if !firs.isEmpty { x = SimDSP.fftConvolve(x, firs: firs) }
        SimDSP.scale(&x, by: SimDSP.dbToLinear(microphone.sensitivityDB))

        // Interface: latency / clock.
        let ifc = interface
        if ifc.clockOffsetPPM != 0 {
            x = SimDSP.resampled(x, clockOffsetPPM: ifc.clockOffsetPPM, delay: ifc.latencySamples, count: count)
        } else {
            x = SimDSP.delayed(x, by: ifc.latencySamples, count: count)
        }

        // Noise, gain, clipping.
        if let n = microphone.selfNoiseDBFS {
            SimDSP.add(&x, SimDSP.noise(count: count, colour: .white, levelDBFS: n,
                                        seed: SimRNG.mix(seed, StreamTag.micNoise)))
        }
        SimDSP.scale(&x, by: SimDSP.dbToLinear(ifc.inputGainDB))
        if let n = ifc.noise {
            SimDSP.add(&x, SimDSP.noise(count: count, colour: n.colour, levelDBFS: n.levelDBFS,
                                        seed: SimRNG.mix(seed, StreamTag.interfaceNoise)))
        }
        if ifc.clips {
            for i in 0..<count { x[i] = min(1, max(-1, x[i])) }
        }
        return x
    }
}
